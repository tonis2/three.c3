<*
 `three.setAnimationLoop` — a callback the host runs once per frame.

 `main.c3` has always rendered every iteration, and `MeshPass` holds one
 persistent scene and one persistent camera, so the window has always been a live
 view of mutable state. What was missing is a way for a *script* to be part of
 that: without it, every change to the scene has to arrive as a whole tool call,
 which means the smallest possible animation is an agent in the loop at sixty
 frames a second. This file is the second entry point into the engine — the one
 that is not a run.

 ## Why it cannot go through `JsRuntime.run`

 `run` is built for the tool call and every one of its habits is wrong here:

 - It clears `log`, `value` and `error`. Per frame, that erases the result an
 agent is about to read.
 - It starts a fresh GPU validation capture, which would attribute a frame's
 messages to a script that finished minutes ago.
 - It evaluates source as an async body, allocating a promise sixty times a
 second to run a function that already exists.

 So a tick calls the held callback directly. What it shares with `run` is
 the interrupt handler, and only because there is one of those per context.

 ## The three ways a callback stops

 A throw, a budget overrun, and returning a promise. The callback is disabled the
 moment it misbehaves and the reason is kept for the next run to report; retrying
 silently every frame would give an unusable window and nothing to diagnose it
 with, sixty times a second.

 ## What a tick is deliberately not

 Not `requestAnimationFrame` — that is the browser's, and Three.js has no frame
 loop in core either. `WebGLRenderer.setAnimationLoop` is the one name for this
 that is genuinely Three.js's.

 It does not render. The host renders after the tick, in whatever way that host
 renders, which is what lets the whole of this file be driven from a headless
 test with no device at all.
*>
module three;

import std::io;
import std::time;
import std::math;
import std::math::vector;
import fastjs::js;
import std::collections::list;

// What one tick may take before the interrupt handler stops it. Two orders of
// magnitude under a script's budget and one over a frame, which is the gap this
// number wants to sit in: it cannot be reached by anything that is merely slow —
// a callback taking 100 ms has already made the window a slideshow, and killing
// it for that would be the host overruling the author — and it bounds a
// `while (true) {}` to a tenth of a second instead of five.
const long JS_FRAME_BUDGET_MS = 100;

<*
 What a *game's* frame may spend in JavaScript before it is counted as a long one.

 Eight milliseconds is half a 60Hz frame, the point at which a frame's script
 work has stopped leaving room for the draw it exists to set up.

 It covers everything `tick` spends above JavaScript — the input and physics
 handlers, the fixed steps, the animation callback, and the microtasks any of
 them queued — because all four compete with the same draw. Which of them spent
 it is `FrameSpend`'s question, and nothing here guesses at the answer.

 Exceeding it is a count, not a death, and that is the whole difference between
 the two boot modes. Stopping the callback for good is right for an agent — a
 runaway loop must not wedge the tool surface, and the agent is sitting there to
 be told. It is wrong for a game, where the thing that trips a
 hundred-millisecond budget once is a garbage collection, and killing the game
 loop over one is a crash with a polite message.

 It is not wrong quietly either: a game says nothing at all about a long frame.
 `frame_overruns` counts them and `three.frame.ms` splits the last one, and both
 are read when somebody goes looking rather than printed at somebody who was
 reading a log for another reason.

 The hard wall does not go away in game mode; it becomes `JS_BUDGET_MS`.
*>
const long JS_GAME_FRAME_SOFT_MS = 8;

<*
 Microseconds a frame hands the garbage collector after its script work
 (`Engine.gc_step`). Marking and sweeping otherwise happen in small slices
 at the script's own safe points; this does them ahead of time instead.
*>
const long JS_FRAME_GC_US = 200;

// A callback that makes a promise gets this many microtask steps to settle it.
// Small on purpose: the script budget's 100 000 is sized for a whole scene build,
// and per frame it is a licence to hang.
const uint JS_FRAME_MAX_JOBS = 1_000;

// How much of what the callback logged is kept for the next run to read. The
// oldest lines are dropped rather than the newest, because a loop that logs every
// frame fills any buffer immediately and the interesting state is the state it is
// in now.
const usz JS_FRAME_LOG_BYTES   = 8 * 1024;
// The same ceiling for `three.debug.write` from inside a callback. A system that
// writes one entry a frame fills this in a few seconds of a running game, and
// what it costs to overrun is a count rather than a leak.
const usz JS_FRAME_DEBUG_BYTES = 8 * 1024;

fn void? JsRuntime.bind_frame_verbs(&self, js::Value host)
{
	self.js.@bind(host, "setFrame", &js_set_frame, self)!;
	self.js.@bind(host, "setFixed", &js_set_fixed, self)!;
	self.js.@bind(host, "setLate", &js_set_late, self)!;
	self.js.@bind(host, "frameStats", &js_frame_stats, self)!;
	self.js.@bind(host, "frameWait", &js_frame_wait, self)!;
}

<*
 What the loop callbacks are called in the sentences that stop them.

 Constants rather than literals at four call sites, because the frame's three
 sentences are asserted on by name in `test/frame_test.c3` and a second loop that
 phrased its own failures differently would be two vocabularies for one mechanism.
*>
const String FRAME_CALLBACK = "the animation callback";
const String FIXED_CALLBACK = "the fixed loop";
const String LATE_CALLBACK  = "the late systems";

<*
 Where one frame went, in nanoseconds.

 Four spans and the solver, kept apart rather than summed, because the only
 useful question about a frame that ran long is which of them did it and a total
 answers that for none of them. `tick` fills this every frame and
 `three.frame.ms` is these numbers in milliseconds.

 **Nothing here is logged.** A frame that runs long is counted in
 `frame_overruns` and split here for anyone who goes looking; the engine does not
 say anything about it. It used to, and the sentence it said named the animation
 callback for whatever the whole window had spent — which on
 `examples/wumpa_run.js` was a nav solve in a fixed system, with the callback it
 named 2.5 ms of the 20. A line that has to be read past is worse than a reading
 that has to be asked for.

 Four extra clock reads a frame, against the two per system the registry already
 takes to fill `three.systems.report()`.

 `solver_ns` is the odd one out: the solver runs *above* the budgeted window in
 `tick` and is not counted against it, because it is the host's work and
 stopping a script for it would take the wrong thing away. It is measured anyway,
 because a frame whose solver costs four times its script is a frame whose script
 is not the problem, and `total` alone would send somebody to the wrong file.
*>
struct FrameSpend
{
	long handlers_ns;
	long fixed_ns;
	long frame_ns;
	long jobs_ns;
	long solver_ns;
	// Host CPU work for the whole completed frame, excluding the script spans,
	// solver and renderer waits. Filled by the application after tick returns and
	// the draw has completed. A script inside tick still reads the prior record;
	// no script can observe this new record before the outer boundary fills it.
	long host_ns;
}

<*
 What the frame spent in JavaScript — the four spans the budget is measured
 against, and not the solver.
*>
fn long FrameSpend.script_ns(&self)
{
	return self.handlers_ns + self.fixed_ns + self.frame_ns + self.jobs_ns;
}

<*
 Completes the timing record for the tick most recently run.

 `elapsed_ns` spans the tick and its render. `wait_ns` is measured at the actual
 blocking Vulkan calls, never inferred from GPU timestamps. Script and solver
 have their own spans inside tick and remain outside `host`.
*>
fn void JsRuntime.complete_host_frame(&self, long elapsed_ns, long wait_ns = 0)
{
	long accounted = self.frame_spend.script_ns() + self.frame_spend.solver_ns + wait_ns;
	long host = elapsed_ns - accounted;
	self.frame_spend.host_ns = host > 0 ? host : 0;
}

<*
 Says that the frames belong to a program somebody is watching, not to an agent.

 The one switch `JS_GAME_FRAME_SOFT_MS` describes from the other side, and the
 boot that comes off a command line throws it: `--script`, through `app/boot.c3`'s
 `boot_world`. Everything a server runs leaves it alone, which keeps a runaway
 `run_script` callback from wedging the tool surface.

 One-way on purpose. There is no `stop_playing`: the two callers set it before
 anything can register a callback, and a frame policy that changed underneath a
 running loop would mean the same callback was killed or counted depending on
 when it happened to run long.
*>
fn void JsRuntime.play_frames(&self)
{
	self.game_frames = true;
}

<*
 Whether a tick would do anything: is anything registered at all, *or is a clip
 playing*.

 Exposed because it is also the host's "may this window go to sleep" condition,
 and the two must be the same sentence. A loop that idled while a callback was
 registered would stop it dead; a `tick` that ran with nothing registered would
 keep the loop awake forever.

 The clip term is the one that is easy to miss: a game with no
 `setAnimationLoop` at all can still have a door swinging open, and without this
 the window sleeps in the middle of it. Nothing about that reads as a bug in the
 animation code — the clip is playing, the player is stepping, and the frames
 simply stop arriving.
*>
fn bool JsRuntime.is_animating(&self)
{
	if (self.pass != null && self.pass.scene.is_animating()) return true;
	// A promise waiting on a frame, or work a handler queued: both are JavaScript
	// that has to run on the next tick, so both are a reason to have one.
	if (self.frame_waiters.len() > 0 || (self.ready && self.js.jobs_waiting())) return true;
	// A file loading on a worker or a gRPC unary RPC in flight settles on a tick,
	// and a window asleep in the kernel would hold its promise until the mouse moved.
	if (self.loads.len() > 0 || self.grpc_unaries.len() > 0) return true;
	return self.frame_loop.active || self.fixed_loop.active || self.late_loop.active || self.key_handler_count > 0 || self.click_handler.active;
}

<*
 Whether the solver still owes the world a frame.

 Separate from `is_animating` on purpose, and not folded into it: `is_animating`
 is `tick`'s early-return condition, and everything it gates is JavaScript —
 the callback, the handlers, the frame budget. Physics steps *above* that return
 and needs none of it. What this answers is the other question, the one
 `main.c3` asks before it lets the window sleep: is anything still falling.

 @return `true while the active scene has a body the solver is still integrating.`
*>
fn bool JsRuntime.is_simulating(&self)
{
	return self.pass != null && self.pass.scene.physics.is_moving();
}

<*
 Advances every playing clip by what this frame is worth.

 The runtime keeps no clock, and now nothing else does either: the wall-to-game
 conversion, the first-tick guard and the stall clamp all live in
 `GameClock.advance_frame`, which `tick` calls once and hands the result to
 everything that needs a delta. A second consumer differencing the host's reading
 after this one had consumed it would be told that no time had passed.

 Game milliseconds, so a paused clock stops the clips with no flag to test: the
 delta is zero and the early return below is the pause.

 @param dt_ms : `This frame's game milliseconds, from GameClock.advance_frame.`
*>
fn void JsRuntime.step_animations(&self, double dt_ms)
{
	if (self.pass == null || dt_ms <= 0) return;
	self.pass.scene.step_animations((float)(dt_ms / 1000.0));
}

<*
 Puts every rigged character's feet on the ground — `Scene.solve_foot_ik`.

 Unlike the clips it runs on a paused frame too: the solve starts from the clip's
 pose each time, so a pause re-poses to the same picture rather than leaving the
 bones to whatever a script last wrote.
*>
fn void JsRuntime.solve_foot_ik(&self, double dt_ms)
{
	if (self.pass == null) return;
	self.pass.scene.solve_foot_ik((float)(math::max(dt_ms, 0.0) / 1000.0));
}

<*
 Runs the callback once, if there is one.

 The host says what time it is. A tick that read the wall clock could only be
 tested by waiting, and the tests would assert on whatever the machine happened
 to do; `main.c3` passes the elapsed time it already has, and a test passes
 whatever it wants to have happened.

 The input arrives here too, and is taken whether or not anything is registered
 to read it: `three.input.isDown(...)` from an ordinary `run_script` answers
 about the last frame the window drew, which is the only answer that could be
 right.

 What the host says and what the callback is told are not the same number. The
 host's reading is a wall clock; the callback is handed the *game* clock, which
 is that reading through `GameClock.advance_frame` — scaled, clamped and
 stoppable. They differ by nothing on an ordinary frame of an unpaused game,
 which is why the argument keeps Three.js's name, units and monotonicity; they
 differ by everything the moment somebody pauses, and a pause that did not reach
 the callback would be a still world with the propeller still turning.

 @param elapsed_ms : `Milliseconds, monotonic, from whenever the host started counting — a wall clock. What the callback is told is this through the game clock.`
 @param input : `This frame's keyboard and mouse. Default-empty, for a host that has no window and for the checks that only care about the callback.`
 @param xr : `This frame's hand controllers, in tracking space; null off a headset.`
 @return `true when something ran, false when nothing is registered — so a caller can tell an idle loop from a running one without asking twice.`
*>
fn bool JsRuntime.tick(&self, double elapsed_ms, InputState input = { }, HandsReading* xr = null)
{
	// Keys a script is holding folded in beside the window's, before anything
	// reads them — so `three.input.pressed`, `isDown` and every `onKeyDown`
	// handler see one keyboard rather than two. A no-op until something has called
	// `three.input.press`.
	InputState frame = self.synthetic.merge(input);

	// And the pointer, on a host that has no window. With one, `drive_window` has
	// already merged it — above cui's hit test, which is the only place it can go
	// — and what arrives here is the answer. With none there is no `drive_window`,
	// so the tick is the whole of the frame and the same three steps happen here
	// in the same order: `JsRuntime.scripted_pointer_frame` says why that is one
	// arbitration in two hosts rather than two paths.
	//
	// The delta is the *wall* one, read before `advance_frame` moves the clock:
	// it is what the interface's own animations are worth, and a paused game is
	// not a reason for its menu to stop animating.
	if (self.window == null)
	{
		float wall_dt = self.pass.clock.started ? (float)(elapsed_ms - self.pass.clock.last_wall_ms) : 0.0f;
		frame = self.scripted_pointer_frame(frame, elapsed_ms, wall_dt < 0 ? 0.0f : wall_dt);
	}

	// At a desk the mouse and some keys are the hands, and the game sees them
	// only as the hands.
	HandsReading hands = xr != null ? *xr : { };
	if (xr == null && self.hands.emulate)
	{
		uint width = self.renderer != null ? self.renderer.target.extent.width : 0;
		uint height = self.renderer != null ? self.renderer.target.extent.height : 0;
		hands = emulate_hands(&self.pass.camera, &frame, width, height);
		frame = without_emulated(frame);
	}
	if (xr == null)
	{
		hands.head = desk_head(&self.pass.camera);
		hands.head_tracked = true;
	}

	self.take_input(frame);

	// Before the solver, so a kinematic body copied from a hand and the callback
	// both see this frame's pose; and placed again last, after anything that
	// moved the rig.
	// Wall time, read before `advance_frame` moves the clock: a hand moves in the
	// player's seconds, paused game or not.
	double hand_dt = self.pass.clock.started ? (elapsed_ms - self.pass.clock.last_wall_ms) / 1000.0 : 0.0;
	self.hands.step(hands, hand_dt > 0 ? (float)hand_dt : 0.0f);
	self.place_hands();
	defer self.place_hands();

	// The sweep counters, zeroed before anything in the frame can add to them, so
	// `three.stats().sweep` read from a system or the animation callback is about
	// the frame it is being read in. Every scene, not just the rendered one: a
	// script that sweeps the level it is building would otherwise accumulate there
	// for ever. See `SweepCounters`.
	foreach (each : self.pass.scenes)
	{
		each.sweep   = { };
		each.foot_ik = { };
	}

	// The clock first, before anything asks what a frame is worth. One conversion,
	// one answer: the clip player, the solver, the fixed loop, the follow camera
	// and the callback are all handed this number rather than differencing the
	// host's reading themselves, which is what makes `three.clock.timeScale = 0` a
	// pause instead of five separate ones.
	double delta_ms = self.pass.clock.advance_frame(elapsed_ms);

	// Taken every frame, whether or not anything is registered to run them. An
	// accumulator left filling while no fixed loop was set would fire a frame's
	// worth of catch-up the moment one was — a game whose first gameplay step is
	// eight steps long, for no reason a script could see. The count is consumed
	// here and spent below, inside the budget, because spending it is calling into
	// JavaScript.
	int fixed_steps = self.pass.clock.take_fixed_steps();

	// Said once rather than once a frame. A game that has fallen behind drops
	// steps on every frame it is behind on, and a line per frame would bury the
	// sentence under itself; `three.frame.droppedSteps` is the running count for
	// whoever goes looking.
	if (self.pass.clock.dropped_steps > 0 && !self.dropped_reported)
	{
		self.dropped_reported = true;
		io::printfn(
			"three: the fixed loop is behind and dropped %d step(s). "
				"three.frame.droppedSteps is the running count.",
			self.pass.clock.dropped_steps
		);
	}

	// Animation next, and above the early return: the step happens in the host
	// frame *before* the callback, so a callback can read where a character got to
	// this frame rather than where it was last frame — and so a clip plays with no
	// `setAnimationLoop` registered at all, which the early return would otherwise
	// refuse.
	self.step_animations(delta_ms);

	// Physics next, and above the early return, for the same two reasons: a
	// callback should read where a body got to *this* frame, and a scene with
	// bodies but no `setAnimationLoop` still has to fall.
	// 
	// The fixed-rate accumulator is inside `Physics.step` and is C3's, not
	// JavaScript's — an accumulator in the callback would run inside the script
	// budget, so a spiral of death would trip the budget and stop the callback for
	// good rather than merely stutter.
	Clock solver_started = clock::now();
	self.pass.scene.physics.step(self.pass.scene, delta_ms);
	// Gathered in a local and published whole at the end of the frame, on every
	// path out. What `three.frame.ms` answers with is therefore always one
	// *finished* frame: a system reading it mid-frame is told about the frame
	// before, which is complete, rather than about this one, which is three spans
	// short of existing. Half a frame beside a whole solver would be two frames in
	// one answer.
	FrameSpend spend = { .solver_ns = (long)solver_started.to_now() };
	self.report_diverged_bodies();

	// Last of everything, on every path out of this function, which is what the
	// `defer` buys.
	// 
	// Last, because every other step here can move the thing being followed: the
	// clip advances a character, the solver drops it, and the callback below walks
	// it. A follow that ran before any of those would put the camera where the
	// character *was*, and one frame of lateness on a camera reads as the
	// character sliding rather than as the camera trailing.
	// 
	// Every path, because a scene with a falling body and no `setAnimationLoop`
	// takes the early return below and still has a camera that has to keep up.
	// Taken off the defer by the animating path below, which follows before the
	// late systems so they read the camera this frame draws with.
	bool followed = false;
	defer if (!followed) self.follow_camera(delta_ms);

	if (!self.is_animating())
	{
		// No script this frame, but a clip may still have re-posed a rigged character.
		self.solve_foot_ik(delta_ms);
		// Nothing will run this frame, so nothing will be told. Dropped rather than
		// kept, or a world stepping under a scene with no callback grows a list
		// nobody ever reads.
		self.drop_physics_events();
		// The upload queue is a script's promise and not the callback's business,
		// so a scene that registered no loop still gets a mesh a frame rather than
		// waiting for whatever runs next.
		if (self.uploads.len() > 0)
		{
			Clock jobs_started = clock::now();
			self.drain_frame_jobs();
			spend.jobs_ns = (long)jobs_started.to_now();
		}
		self.frame_spend = spend;
		return false;
	}

	self.frame_ticks++;

	// The script budget is borrowed, not replaced: `budget_ns` is what the one
	// interrupt handler reads, and a run may have set its own. Saving it here
	// rather than reaching for `JS_BUDGET_MS` keeps a caller's shorter budget
	// theirs.
	long budget = self.budget_ns;
	// A game gets the long wall and a soft warning; an agent's script gets the
	// short wall and no second chance. See `JS_GAME_FRAME_SOFT_MS`.
	//
	// A host that turned the script budget off — a pipeline runner, whose one
	// step of work is longer than any frame — has turned this wall off too: the
	// work it awaits across frames runs here, in the job drain.
	self.budget_ns = self.script_budget_ns == 0 ? 0 : (self.game_frames ? JS_BUDGET_MS : JS_FRAME_BUDGET_MS) * 1_000_000;
	self.started = clock::now();
	self.timed_out = false;
	self.in_frame = true;

	// Before the callbacks, not after: the overlay is one line for one frame, and
	// what survives this is what the frame that just ran asked for. See
	// `UiLayer.expire_overlay`.
	if (self.renderer != null) self.renderer.ui.expire_overlay();

	// Input first, then the animation. A handler that moves something and a
	// callback that draws the consequence in the same frame is the order a person
	// expects; the other way round shows every keypress one frame late.
	// Each span is read off `started` rather than timed with a clock of its own, so
	// the four of them add up to exactly what the budget is checked against and no
	// frame goes missing between them. See `FrameSpend` for what four clock reads
	// buy.
	self.dispatch_keys();
	// Each step is skipped once the budget is gone, rather than called and
	// interrupted on its first instruction: a callback stopped for someone else's
	// overrun would be stopped for good, for a failure that is not its own.
	if (!self.timed_out) self.dispatch_click();
	// After input and before the callback: the events describe the step that
	// already happened, so a handler that reacts to a hit and a callback that draws
	// the consequence run in that order within one frame.
	if (!self.timed_out) self.dispatch_physics_events();
	long after_handlers = (long)self.started.to_now();
	// Fixed steps before the frame callback, so a callback drawing the consequence
	// of a gameplay step draws this frame's rather than last frame's. The same
	// ordering argument the clip and the solver make one level up, and it is why
	// both of those are above the early return while this is not: they are the
	// host's work and this is a script's.
	if (!self.timed_out && self.fixed_loop.active) self.call_fixed(fixed_steps);
	long after_fixed = (long)self.started.to_now();
	if (!self.timed_out && self.frame_loop.active) self.call_frame(self.pass.clock.time * 1000.0);
	long after_frame = (long)self.started.to_now();
	if (!self.timed_out) self.wake_frame_waiters();
	if (!self.timed_out) self.drain_frame_jobs();
	long after_jobs = (long)self.started.to_now();

	// Feet on the ground, once everything that moves a character has: the clips
	// above, and the systems that walk it and re-pose it. Before the follow and the
	// late systems, so a camera or a label sees the lowered pelvis, and before the
	// draw builds the palette from the bones.
	self.solve_foot_ik(delta_ms);

	// The follow, now rather than at the defer, and then whatever has to agree
	// with where it put the camera: a label projected over a character by a
	// frame system reads the camera before this moves it, and trails it by a
	// frame for as long as the camera is gliding.
	self.follow_camera(delta_ms);
	followed = true;
	if (!self.timed_out && self.late_loop.active) self.call_late(self.pass.clock.time * 1000.0);
	long after_late = (long)self.started.to_now();

	spend.handlers_ns = after_handlers;
	spend.fixed_ns = after_fixed - after_handlers;
	// What the steps cost, handed back to the clock so the next frame's cap is on
	// the time they took and not only on how many there were — `take_fixed_steps`.
	self.pass.clock.note_fixed_spend(spend.fixed_ns / 1e6);
	spend.frame_ns = after_frame - after_fixed;
	spend.jobs_ns = after_jobs - after_frame;
	// Late systems are frame systems that run later, and are counted as such.
	spend.frame_ns += after_late - after_jobs;
	self.frame_spend = spend;

	self.in_frame = false;
	self.budget_ns = budget;

	// The frame's script work is done: give the collector its slice here, outside
	// the spans the budget counts, so less of it lands inside a callback.
	// Handles of nodes removed by the game, now and then rather than every frame.
	if (self.frame_ticks % 64 == 0) self.prune_handles();
	self.js.gc_step(JS_FRAME_GC_US);

	// Measured after the frame rather than interrupted during it: a frame that ran
	// long has already cost what it cost, and the only useful thing left to do with
	// that fact is count it where somebody can read it.
	// 
	// Counted and not said. `frame_error` is for a callback that was STOPPED — a
	// throw, a promise, the hard wall — and every one of those is a thing the
	// script has to be told about because its loop is gone. A frame that merely
	// ran long is still running, and a line about it is a line between the reader
	// and the reasons a loop actually stopped. `frame_overruns` and
	// `three.frame.ms` are there for whoever wants to know.
	if (self.game_frames && !self.timed_out && spend.script_ns() > JS_GAME_FRAME_SOFT_MS * 1_000_000)
	{
		self.frame_overruns++;
	}

	self.trim_frame_log();
	return true;
}

<*
 The animation callback, called once.

 @param time_ms : `The game clock in milliseconds. See tick on why it is not the host's reading.`
*>
fn void JsRuntime.call_frame(&self, double time_ms)
{
	if (!self.call_loop(self.frame_loop.get(self.js), time_ms, FRAME_CALLBACK)) self.clear_frame();
}

// The late systems, once, after the follow camera. `call_frame`'s contract.
fn void JsRuntime.call_late(&self, double time_ms)
{
	if (!self.call_loop(self.late_loop.get(self.js), time_ms, LATE_CALLBACK)) self.clear_late();
}

<*
 The fixed callback, called once per step this frame owes.

 The dt it is handed is a constant, which is the whole of what a fixed step is
 for: the same number every call whatever the frame rate did, so an integration
 written against it produces the same trajectory on a slow machine as on a fast
 one. `GameClock` has the accumulator and the cap.

 The loop stops on the first step that fails, rather than running the remaining
 seven into a callback that has already been taken away — and it stops on a
 budget overrun without calling again, so a step is never interrupted on its
 first instruction for somebody else's overrun.
*>
fn void JsRuntime.call_fixed(&self, int steps)
{
	double dt = self.pass.clock.fixed_dt();
	for (int i = 0; i < steps; i++)
	{
		if (self.timed_out) break;
		if (!self.call_loop(self.fixed_loop.get(self.js), dt, FIXED_CALLBACK, keep_on_timeout: true))
		{
			// **A step that ran out of budget is not a step that misbehaved.** Of
			// the three ways a callback can fail, a throw and a promise are the
			// script being wrong about what a callback *is*, and there is nothing
			// to do with those but take it away. The wall is the game having been
			// slow for one frame, and taking the gameplay loop away for that
			// leaves a window that still draws and no longer plays — which reads
			// as the game having crashed while the picture kept moving.
			//
			// So the rest of this frame's steps are skipped, `take_fixed_steps`
			// keeps the next frame from owing them back, and the loop runs again
			// next frame.
			if (self.timed_out) return;
			self.clear_fixed();
			return;
		}
	}
}

<*
 Releases what a frame callback answered, and refuses a promise: it has to finish
 inside the frame. Asked only of an object, so a callback that returns nothing —
 which is all of them — costs one tag comparison.

 @param who : `The callback, as the sentence names it: "the click handler".`
 @return `false when it answered with a promise. The reason is already reported.`
*>
fn bool JsRuntime.settle_answer(&self, js::Value answer, String who)
{
	if (!self.is_thenable(answer)) return true;
	self.report_frame_failure(string::tformat("%s returned a promise. It has to finish inside the frame, "
		"so it must be synchronous — do the awaiting in a run_script instead", who));
	return false;
}

<*
 Calls one of the frame's event handlers and says whether it survived: a throw,
 a timeout or a promise stops it, and is reported once in a sentence naming `who`.
 The arguments stay the caller's to release.
*>
fn bool JsRuntime.call_handler(&self, js::Value handler, js::Value[] args, String who)
{
	bool survived;
	@pool()
	{
		js::Value? answer = self.js.call(handler, js::UNDEFINED, args);
		if (catch err = answer)
		{
			self.report_frame_failure(self.timed_out ? self.frame_timeout_message()
				: string::tformat("%s threw and was stopped: %s", who, self.js.take_error(tmem)));
			survived = false;
		}
		else
		{
			survived = self.settle_answer(answer, who);
		}
	};
	return survived;
}

<*
 Calls one of the loop callbacks once and says whether it survived.

 Shared because the three ways a callback stops are a property of *being called
 inside a frame* rather than of which callback it is. What is not shared is which
 reference gets released, which is why this reports the failure and the caller
 does the clearing.

 @param what : `Which callback, for the sentence: FRAME_CALLBACK, FIXED_CALLBACK or LATE_CALLBACK.`
 @param keep_on_timeout : `The caller will keep the callback if the budget was what stopped it — see call_fixed. The reason is still reported, once.`
 @return `false when the call did not finish. The reason is already reported.`
*>
fn bool JsRuntime.call_loop(&self, js::Value callback, double arg, String what, bool keep_on_timeout = false)
{
	bool survived = true;
	@pool()
	{
		js::Value[1] args = { js::number(arg) };
		js::Value? answer = self.js.call(callback, js::UNDEFINED, &args);

		if (catch err = answer)
		{
			if (self.timed_out && keep_on_timeout)
			{
				// Drained rather than left pending: the context is being handed
				// back to a loop that will call into it again next frame, and an
				// exception nobody took would surface there instead.
				self.js.take_exception();
				// Once, for the reason above `report_frame_failure`: this one can
				// happen on every frame of a slow patch, where the other two
				// happen once and end the loop.
				if (!self.loop_overrun_reported)
				{
					self.loop_overrun_reported = true;
					self.report_frame_failure(
						string::tformat(
							"%s ran for longer than %d ms in one frame. The rest of that frame's steps "
								"were dropped and the loop is still running",
							what,
							self.budget_ns / 1_000_000
						)
					);
				}
			}
			else
			{
				self.report_frame_failure(
					self.timed_out ? self.loop_timeout_message(what)
						: string::tformat("%s threw and was stopped: %s", what, self.js.take_error(tmem))
				);
			}
			survived = false;
		}
		else
		{
			survived = self.settle_answer(answer, what);
		}
	};
	return survived;
}

<*
 Settles every `three.nextFrame()` promise that was waiting when this tick began.

 The list is taken whole before any is called: a continuation that awaits the
 next frame again adds to the fresh list, and is woken by the next tick rather
 than by this one — which is what makes `while (busy) await three.nextFrame()`
 one iteration a frame.
*>
fn void JsRuntime.wake_frame_waiters(&self)
{
	if (self.frame_waiters.len() == 0) return;
	List{js::Root} waking = self.frame_waiters;
	self.frame_waiters = { };
	self.frame_waiters.init(mem, 4);
	defer waking.free();
	foreach (&resolve : waking)
	{
		if (catch self.js.call(self.js.held(*resolve))) self.js.take_exception();
		self.js.drop(resolve);
	}
}

// Drops every waiter without settling it — the context is going.
fn void JsRuntime.clear_frame_waiters(&self)
{
	foreach (&resolve : self.frame_waiters) self.js.drop(resolve);
	self.frame_waiters.free();
}

<*
 Forgets the callback, releasing the reference to it.

 Called by `setAnimationLoop(null)`, by a replacement, by every way a callback
 can fail, and by `JsRuntime.close` — which is the one that matters, because it
 has to happen while there is still a context to release into.
*>
fn void JsRuntime.clear_frame(&self)
{
	self.frame_loop.release(self.js);
}

// The same, for the fixed loop. `close` calls both, and for the same reason: the
// reference has to go back while there is still a context to give it to.
fn void JsRuntime.clear_fixed(&self)
{
	self.fixed_loop.release(self.js);
}

// And for the late systems.
fn void JsRuntime.clear_late(&self)
{
	self.late_loop.release(self.js);
}

<*
 Stops the callback and keeps the reason.

 The reason outlives the callback on purpose. An animation that dies has no other
 way to say so: nobody is reading a terminal, the window simply stops moving, and
 the next tool call is the first moment anyone is listening.
*>
fn void JsRuntime.stop_frame(&self, String why)
{
	self.clear_frame();
	self.report_frame_failure(why);
}

<*
 Keeps one reason for the next run to report.

 Appended rather than replacing, because a frame has more than one thing that can
 fail in it — the animation callback and any number of key handlers — and the
 first failure is usually the one that explains the rest. Each of them stops the
 first time it misbehaves, so this is bounded by the number of things registered
 rather than by how long the window has been open.
*>
fn void JsRuntime.report_frame_failure(&self, String why)
{
	if (self.frame_error.len() > 0) self.frame_error.append_char('\n');
	self.frame_error.append_string(why);
}

<*
 Reads off `budget_ns` rather than off `JS_FRAME_BUDGET_MS`, for a reason an
 injection found: with the constant in the message, a tick that forgot to install
 the frame budget at all still produced the sentence "longer than 100 ms" — after
 running for the script's five seconds. The number and the thing it names have to
 come from the same place, or the message is free to be wrong in exactly the case
 it is read in.
*>
fn String JsRuntime.frame_timeout_message(&self) => self.loop_timeout_message(FRAME_CALLBACK);

// The same sentence for whichever loop ran long. See `frame_timeout_message` for
// why the number comes off `budget_ns` rather than off the constant.
fn String JsRuntime.loop_timeout_message(&self, String what)
{
	return string::tformat(
		"%s ran for longer than %d ms in one frame and was stopped",
		what,
		self.budget_ns / 1_000_000
	);
}

<*
 Whether the value is a promise, or anything else that would want awaiting.

 Duck-typed rather than checked against `Promise`, which is what `await` itself
 does: a hand-rolled thenable would hang the frame exactly as a promise would.
*>
fn bool JsRuntime.is_thenable(&self, js::Value value)
{
	if (!value.is_object()) return false;
	// A real promise answers without a property lookup.
	if (js::promise_state(value) != NOT_A_PROMISE) return true;
	js::Value? then = self.js.get(value, "then");
	if (catch then)
	{
		self.js.take_exception();
		return false;
	}
	return then.is_function();
}

<*
 Settles whatever the callback queued, inside the same frame.

 A synchronous callback can still create microtasks — `Promise.resolve().then()`
 is one line — and leaving them queued would run them at some arbitrary later
 tick, with the frame log and the frame budget belonging to a different frame.
*>
fn void JsRuntime.drain_frame_jobs(&self)
{
	// One queued mesh, at most, and before the jobs — so the promise it settles
	// is one of the microtasks this frame goes on to run. A kit a script asked
	// for asynchronously therefore arrives a mesh a frame, which is the whole
	// difference between it and `scene.add`.
	self.step_upload();
	// And one file a worker has finished reading, for the same reason: its
	// promise resolves into this frame's jobs. One that is still reading is
	// left alone, so the frame never waits for a worker.
	self.step_load();
	// Settle any unary gRPC calls completed by background I/O threads without blocking.
	self.step_grpc();

	uint drained = 0;
	while (self.js.jobs_waiting() && drained < JS_FRAME_MAX_JOBS)
	{
		self.step_job();
		drained++;
		if (self.timed_out) break;
	}
	if (self.timed_out) @pool() { self.stop_frame(self.frame_timeout_message()); };
}

// ============================================================================
// The log the frames write into
// ============================================================================

<*
 Drops the oldest lines once the frame log is over its cap.

 Trimming on a line boundary rather than on a byte matters more than it looks:
 half a line of JSON at the top of a result is the kind of thing an agent tries
 to parse. What is dropped is counted, because a log that silently begins in the
 middle is a log that will be read as the beginning.
*>
fn void JsRuntime.trim_frame_log(&self)
{
	if ((usz)self.frame_log.len() <= JS_FRAME_LOG_BYTES) return;

	String text = self.frame_log.str_view();
	usz cut     = text.len - JS_FRAME_LOG_BYTES;
	while (cut < text.len && text[cut] != '\n') cut++;
	if (cut < text.len) cut++;

	long dropped = 0;
	for (usz i = 0; i < cut; i++)
	{
		if (text[i] == '\n') dropped++;
	}
	// One enormous line with no newline in it: something was dropped, so say one
	// rather than none.
	if (dropped == 0) dropped = 1;

	self.frame_dropped += dropped;
	self.frame_log.delete(0, (sz)cut);
}

<*
 Moves what the frames logged into the run that is starting.

 Both halves are labelled. Unlabelled, the callback's lines arrive above the
 script's own and read as the script's own — an agent debugging its script would
 be reading output from a function it wrote ten calls ago. The markers cost two
 lines and only appear when a frame actually logged something.
*>
fn void JsRuntime.drain_frame_log(&self)
{
	if (self.frame_log.len() == 0 && self.frame_dropped == 0) return;

	if (self.frame_dropped > 0)
	{
		self.log.appendf("[animation loop, %d earlier lines dropped]\n", self.frame_dropped)!!;
	}
	else
	{
		self.log.append_string("[animation loop]\n");
	}

	String lines = self.frame_log.str_view();
	if (lines.len > 0)
	{
		self.log.append_string(lines);
		// A callback stopped mid-line by the budget leaves one unterminated, and
		// the marker below has to start on its own line regardless.
		if (lines[lines.len - 1] != '\n') self.log.append_char('\n');
	}
	self.log.append_string("[script]\n");

	self.frame_log.clear();
	self.frame_dropped = 0;
}

<*
 The callbacks' debug entries into the run's, ahead of anything the script writes.

 No `[animation loop]` marker around them, unlike `drain_frame_log`: these are
 data and not lines, an entry says what it is, and a bare string in the middle of
 an array of objects would be the noise the marker exists to prevent. The one
 exception is the overflow count, which has nowhere else to be said.
*>
fn void JsRuntime.drain_frame_debug(&self)
{
	if (self.frame_debug.len() == 0 && self.frame_debug_dropped == 0) return;

	if (self.frame_debug_dropped > 0)
	{
		if (self.debug.len() > 0) self.debug.append_char(',');
		self.debug.appendf(`"[animation loop, %d later entries dropped]"`, self.frame_debug_dropped)!!;
	}
	if (self.frame_debug.len() > 0)
	{
		if (self.debug.len() > 0) self.debug.append_char(',');
		self.debug.append_string(self.frame_debug.str_view());
	}

	self.frame_debug.clear();
	self.frame_debug_dropped = 0;
}

<*
 Moves what the frames said into a host that has a terminal instead of an agent.

 `stop_frame` keeps its reason for the next run to report, and under `--mcp` that
 is exactly right: nobody is reading a terminal, and the next tool call is the
 first moment anyone is listening. A `--script` boot with no listener has no
 next run at all — the callback dies, the window stops moving,
 and the reason sits in a buffer until the process exits. That is the case this
 exists for, and why `main.c3` only calls it when nothing is serving: draining it
 with a server up would take the log away from the agent about to ask for it.

 The failure comes after the lines rather than before, because it is the last
 thing that happened — a callback logs and *then* throws.

 Appended, and the caller clears. One buffer for a whole loop that may run for
 hours is the point; a function that allocated a string per frame would be sixty
 allocations a second to say nothing at all.

 @param out : `Appended to. Cleared by the caller, so an empty result is a frame that said nothing.`
*>
fn void JsRuntime.take_frame_output(&self, DString* out)
{
	if (self.frame_dropped > 0)
	{
		out.appendf("[%d earlier lines dropped]\n", self.frame_dropped)!!;
		self.frame_dropped = 0;
	}

	String lines = self.frame_log.str_view();
	if (lines.len > 0)
	{
		out.append_string(lines);
		// A callback stopped mid-line by the budget leaves one unterminated, and
		// whatever is printed next must not continue it.
		if (lines[lines.len - 1] != '\n') out.append_char('\n');
		self.frame_log.clear();
	}

	String why = self.frame_error.str_view();
	if (why.len > 0)
	{
		out.append_string(why);
		if (why[why.len - 1] != '\n') out.append_char('\n');
		self.frame_error.clear();
	}
}

// ============================================================================
// The binding
// ============================================================================

<*
 Replace a loop callback, or stop it with null or undefined.

 The type checking a caller sees lives in the prelude beside the name they typed;
 what is left here is the check that cannot be spelled in JavaScript, which is
 that the thing being held is callable at all. `__three` is reachable from a
 script, and a non-function held here would throw once a frame forever after.
 The old callback is done either way, so a refused registration does not look
 accepted.
*>
fn void? JsRuntime.replace_loop(&self, HeldFn* loop, js::Value f, String refusal)
{
	loop.release(self.js);
	if (f.is_nullish()) return;
	if (!f.is_function()) return self.js.fail("%s", refusal)~;
	loop.hold(self.js, f);
}

// `__three.setFrame(fn)`: the animation loop, once a frame, where a script draws.
fn void? js_set_frame(JsRuntime* self, js::Value f)
{
	return self.replace_loop(&self.frame_loop, f, "three.setAnimationLoop(fn) wants a function, or null to stop");
}

<*
 `__three.setFixed(fn)`: the fixed loop, called however many times the clock owes,
 where a script simulates. A second callback rather than an argument to the first,
 so frame-rate independence is not an `if` inside one function.
*>
fn void? js_set_fixed(JsRuntime* self, js::Value f)
{
	return self.replace_loop(&self.fixed_loop, f, "three.setFixedLoop(fn) wants a function, or null to stop");
}

// `__three.setLate(fn)`: after the follow camera moved. Only `three.systems` calls it.
fn void? js_set_late(JsRuntime* self, js::Value f)
{
	return self.replace_loop(&self.late_loop, f, "setLate(fn) wants a function, or null to stop");
}

// Where the last finished frame went, in milliseconds. `solver` is outside `total`,
// as it is outside the budget — see `FrameSpend`.
struct FrameMs
{
	double total;
	double handlers;
	double fixed;
	double frame;
	double jobs;
	double solver;
	double host;
}

<*
 `three.frame`: how the frames have gone. `droppedSteps` is fixed steps the clock
 owed and gave up on, as a running total: the question worth asking is whether the
 game ever fell behind.
*>
struct FrameStats
{
	bool running;
	double ticks;
	double overruns;
	double dropped_steps;
	FrameMs ms;
}

// `__three.frameStats()`.
fn FrameStats js_frame_stats(JsRuntime* self)
{
	FrameSpend spend = self.frame_spend;
	return {
		.running = self.frame_loop.active,
		.ticks = (double)self.frame_ticks,
		.overruns = (double)self.frame_overruns,
		.dropped_steps = (double)self.pass.clock.dropped_steps,
		.ms = {
			.total = spend.script_ns() / 1e6,
			.handlers = spend.handlers_ns / 1e6,
			.fixed = spend.fixed_ns / 1e6,
			.frame = spend.frame_ns / 1e6,
			.jobs = spend.jobs_ns / 1e6,
			.solver = spend.solver_ns / 1e6,
			.host = spend.host_ns / 1e6,
		},
	};
}

<*
 Moves the camera to wherever the thing it is attached to got to this frame.

 A no-op — one boolean — for every scene that has not attached anything.

 A node that has gone takes the attachment with it. The camera belongs to the
 host and survives `new three.Scene()`; the node it was following does not, and
 neither does one that was `remove`d. So the attachment is dropped and the camera
 is left exactly where it was: throwing would raise from inside a tick that no
 script called, and keeping a dead `NodeId` would either follow whatever reused
 the slot — the generation check is what stops that — or quietly follow nothing
 for the rest of the session.

 It is dropped *silently*, and `three.camera.attached` reading `null` is how a
 script finds out. A frame log line would be written sixty times a second by the
 one thing that can produce this.

 @param dt_ms : `The frame's elapsed milliseconds, for the lag. The same delta the animation step was given.`
*>
fn void JsRuntime.follow_camera(&self, double dt_ms)
{
	if (!self.pass.follow.active) return;

	Node* node = self.pass.scene.node(self.pass.follow.node);
	if (node == null)
	{
		self.pass.follow = { };
		return;
	}

	// The solver writes local transforms and marks nodes dirty; nothing has
	// propagated them to world matrices yet this frame — `Scene.update` does that
	// while building the draw list, which happens after this. Asking here is what
	// makes the anchor this frame's rather than the last one's, and it is not a
	// second walk: `Scene.matrices_current` makes the repeat a compare.

	self.pass.scene.update_world_matrices();

	// The whole matrix rather than its translation column, because a follow with
	// `local: true` reads the offset in the node's own frame and the rotation is
	// where that frame lives. `apply_world` pulls the anchor out of it.
	self.pass.follow.apply_world(&self.pass.camera, node.world, (float)dt_ms);

	// The orbit point moved, so the reach the planes were derived against did too.
	// `Controls` calls this after every gesture for the same reason.
	self.pass.derive_camera_planes();
}

<*
 `three.nextFrame()`'s host half: keeps the promise's resolve function until the
 next tick. See `wake_frame_waiters`.
*>
fn void? js_frame_wait(JsRuntime* self, js::Value resolve)
{
	if (!resolve.is_function()) return self.js.fail("frameWait wants the promise's resolve function")~;
	self.frame_waiters.push(self.js.hold(resolve));
}

<*
 Puts the hands, and every node kept on one, where the rig says they are.
*>
fn void JsRuntime.place_hands(&self)
{
	self.hands.to_world(self.pass.camera.target, self.pass.camera.yaw);
	self.pass.scene.update_tracked(&self.hands);
}
