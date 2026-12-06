<*
 `three.grpc` — generic gRPC over HTTP/2 client transport for scripts.

 Keeps the engine completely game-agnostic: this layer handles HTTP/2 framing,
 HPACK, 5-byte gRPC length-prefixed framing, and a dedicated background I/O thread
 per channel, exchanging raw Protobuf byte slices (`Uint8Array` / `ArrayBuffer`)
 with JavaScript. Schema changes never require rebuilding the engine binary.

 ## Threading and bounded queues

 Each channel owns one worker thread that connects over TCP and drives `GrpcClient`
 with a short `step(2)` poll loop so the 72 Hz render & JS thread never blocks on
 network I/O. Cross-thread queues are mutex-guarded and bounded:
 - Outbound commands (`GRPC_MAX_OUTBOUND_CMDS`): `send()` returns `false` if full.
 - Inbound bidi frames (`GRPC_MAX_INBOUND_FRAMES` per stream): drops oldest on
   overflow so memory stays capped even if a script stops polling.

 Unary RPCs settle through `JsRuntime.step_grpc()` inside `drain_frame_jobs()`
 (and `wait_for_grpc()` during top-level `await`), matching `three.loadAsync`.
 Bidirectional streams are poll-driven (`stream.poll()`), avoiding callback
 re-entrancy hazards inside fixed or animation systems.
*>
module three;

import grpc;
import grpc::h2;
import grpc::transport;
import fastjs::js;
import std::collections::list;
import std::thread;
import std::time;
import std::time::clock;

<* Upper bound on queued outbound commands per gRPC channel. *>
const sz GRPC_MAX_OUTBOUND_CMDS = 1024;

<* Upper bound on unread inbound frames buffered per bidirectional stream. *>
const sz GRPC_MAX_INBOUND_FRAMES = 512;

<* Background worker temp arena initial size. *>
const sz GRPC_IO_POOL_BYTES = 64 * 1024;

<* Lifecycle state of one background gRPC channel. *>
enum GrpcChannelState : char
{
	CONNECTING,
	READY,
	CLOSED,
}

<* Command queued by the JS thread for the channel's background I/O thread. *>
enum GrpcCmdKind : char
{
	START_UNARY,
	OPEN_BIDI,
	SEND_MSG,
	HALF_CLOSE,
	CANCEL,
}

<* One outbound command crossing from the JS thread to the I/O thread. *>
struct GrpcCmd
{
	GrpcCmdKind kind;
	uint call_id;
	<* Method path for START_UNARY / OPEN_BIDI. Owned by channel allocator. *>
	String method;
	<* Message bytes for START_UNARY / SEND_MSG. Owned by channel allocator. *>
	char[] payload;
	<* Unary deadline in milliseconds. *>
	long timeout_ms;
}

<* Release memory owned by a queued GrpcCmd. *>
fn void GrpcCmd.free(&self, Allocator allocator)
{
	if (self.method.len > 0) self.method.free(allocator);
	if (self.payload.len > 0) alloc::free(allocator, self.payload.ptr);
	*self = { };
}

<* Completed unary RPC waiting for the JS thread to resolve its promise. *>
struct GrpcUnaryResult
{
	uint call_id;
	grpc::StatusCode status;
	String message;
	char[] payload;
}

<* Release memory owned by a GrpcUnaryResult. *>
fn void GrpcUnaryResult.free(&self, Allocator allocator)
{
	if (self.message.len > 0) self.message.free(allocator);
	if (self.payload.len > 0) alloc::free(allocator, self.payload.ptr);
	*self = { };
}

<* Per-stream inbound frame mailbox shared between I/O thread and JS `stream.poll()`. *>
struct GrpcBidiMailbox
{
	uint call_id;
	List {char[]} rx_frames;
	bool closed;
	grpc::StatusCode status;
	String message;
}

<* Release all buffered frames and message text for one bidi mailbox. *>
fn void GrpcBidiMailbox.free(&self, Allocator allocator)
{
	foreach (frame : self.rx_frames)
	{
		if (frame.len > 0) alloc::free(allocator, frame.ptr);
	}
	self.rx_frames.free();
	if (self.message.len > 0) self.message.free(allocator);
	*self = { };
}

<* Active call tracked solely on the channel's background I/O thread. *>
struct IoActiveCall @local
{
	uint call_id;
	h2::StreamId stream_id;
	bool is_unary;
	Clock started;
	long timeout_ms;
}

<* One gRPC channel owning its background I/O thread and bounded queues. *>
struct GrpcChannel
{
	uint id;
	<* Main thread's heap allocator so cross-thread allocations match the leak tracker. *>
	Allocator allocator;
	String host;
	int port;
	long connect_timeout_ms;
	bool use_tls;
	String ca_pem;
	String server_name;
	bool insecure_skip_verify;

	Mutex mu;
	GrpcChannelState state;
	String last_error;
	uint next_call_id;
	List {GrpcCmd} cmds;
	List {GrpcUnaryResult} completed_unary;
	List {GrpcBidiMailbox} mailboxes;

	<* Set to 1 by the main thread to ask the I/O thread to exit. *>
	int stop_requested;
	Thread thread;
	bool spawned;
}

<* One in-flight JS unary promise awaiting a GrpcUnaryResult from the I/O thread. *>
struct PendingGrpcUnary
{
	uint channel_id;
	uint call_id;
	js::Root resolve;
	js::Root reject;
}

<*
 Bind the `three.grpc` flat host verbs onto `globalThis.__three`.

 @return? js::THREW
*>
fn void? JsRuntime.bind_grpc_verbs(&self, js::Value host)
{
	self.js.@bind(host, "grpcTlsSupported", &js_grpc_tls_supported, self)!;
	self.js.@bind(host, "grpcConnect", &js_grpc_connect, self)!;
	self.js.@bind(host, "grpcChannelInfo", &js_grpc_channel_info, self)!;
	self.js.@bind(host, "grpcClose", &js_grpc_close, self)!;
	self.js.@bind(host, "grpcCloseAll", &js_grpc_close_all, self)!;
	self.js.@bind(host, "grpcUnary", &js_grpc_unary, self)!;
	self.js.@bind(host, "grpcBidiOpen", &js_grpc_bidi_open, self)!;
	self.js.@bind(host, "grpcBidiSend", &js_grpc_bidi_send, self)!;
	self.js.@bind(host, "grpcBidiHalfClose", &js_grpc_bidi_half_close, self)!;
	self.js.@bind(host, "grpcBidiCancel", &js_grpc_bidi_cancel, self)!;
	self.js.@bind(host, "grpcBidiPoll", &js_grpc_bidi_poll, self)!;
	self.js.@bind(host, "grpcBidiState", &js_grpc_bidi_state, self)!;
	self.js.@bind(host, "grpcBidiDrop", &js_grpc_bidi_drop, self)!;
}

<* Return a lowercase state label for JS inspection. *>
fn String channel_state_label(GrpcChannelState s) @local
{
	switch (s)
	{
		case CONNECTING: return "connecting";
		case READY: return "ready";
		case CLOSED: return "closed";
	}
}

<* Copy a byte slice using allocator; empty slices return `{}`. *>
fn char[] copy_bytes(Allocator allocator, char[] src) @local
{
	if (src.len == 0) return { };
	char[] out = alloc::new_array(allocator, char, src.len);
	mem::copy(out.ptr, src.ptr, src.len);
	return out;
}

<* Find a channel pointer by id. *>
fn GrpcChannel* find_grpc_channel(JsRuntime* self, uint id) @local
{
	foreach (ch : self.grpc_channels)
	{
		if (ch.id == id) return ch;
	}
	return null;
}

<* Find a bidi mailbox inside ch while ch.mu is locked. *>
fn GrpcBidiMailbox* find_mailbox_locked(GrpcChannel* ch, uint call_id) @local
{
	foreach (&mb : ch.mailboxes)
	{
		if (mb.call_id == call_id) return mb;
	}
	return null;
}

<* Transition ch to CLOSED with a reason and fail all queued/open calls (must hold ch.mu). *>
fn void fail_channel_locked(GrpcChannel* ch, grpc::StatusCode code, String reason) @local
{
	ch.state = CLOSED;
	if (reason.len > 0 && ch.last_error.len == 0)
	{
		ch.last_error = reason.copy(ch.allocator);
	}
	String detail = ch.last_error.len > 0 ? ch.last_error : reason;

	foreach (&cmd : ch.cmds)
	{
		if (cmd.kind == START_UNARY)
		{
			ch.completed_unary.push({
				.call_id = cmd.call_id,
				.status = code,
				.message = detail.len > 0 ? detail.copy(ch.allocator) : "",
			});
		}
		cmd.free(ch.allocator);
	}
	ch.cmds.clear();

	foreach (&mb : ch.mailboxes)
	{
		if (!mb.closed)
		{
			mb.closed = true;
			mb.status = code;
			if (detail.len > 0 && mb.message.len == 0) mb.message = detail.copy(ch.allocator);
		}
	}
}

<* Background worker thread entry point for one GrpcChannel. *>
fn int grpc_io_main(void* arg) @local
{
	GrpcChannel* ch = (GrpcChannel*)arg;
	mem::@scoped(ch.allocator)
	{
		@pool_init(mem, GRPC_IO_POOL_BYTES)
		{
			ch.io_loop();
		};
	};
	return 0;
}

<* Fail any still-active calls tracked by the I/O thread when shutting down or disconnecting. *>
fn void fail_active_calls(GrpcChannel* ch, List {IoActiveCall}* active, grpc::StatusCode code, String reason) @local
{
	ch.mu.@in_lock()
	{
		foreach (&call : *active)
		{
			if (call.is_unary)
			{
				ch.completed_unary.push({
					.call_id = call.call_id,
					.status = code,
					.message = reason.len > 0 ? reason.copy(ch.allocator) : "",
				});
			}
			else if (GrpcBidiMailbox* mb = find_mailbox_locked(ch, call.call_id))
			{
				if (!mb.closed)
				{
					mb.closed = true;
					mb.status = code;
					if (reason.len > 0 && mb.message.len == 0) mb.message = reason.copy(ch.allocator);
				}
			}
		}
		fail_channel_locked(ch, code, reason);
	};
	active.clear();
}

<* Find an active I/O call index by call_id. *>
fn sz find_active_call(List {IoActiveCall}* active, uint call_id) @local
{
	foreach (i, &call : *active)
	{
		if (call.call_id == call_id) return i;
	}
	return -1;
}

<* Main loop executed on the channel's dedicated background network thread. *>
fn void GrpcChannel.io_loop(&self)
{
	GrpcClient client;
	if (self.use_tls)
	{
		if (catch err = client.connect_tls(self.allocator, self.host, self.port, {
			.ca_pem = self.ca_pem,
			.server_name = self.server_name,
			.insecure_skip_verify = self.insecure_skip_verify,
		}, self.connect_timeout_ms))
		{
			String detail = client.last_error();
			String why = detail.len > 0
				? string::format(self.allocator, "TLS connect %s:%d failed (%s): %s", self.host, self.port, err, detail)
				: string::format(self.allocator, "TLS connect %s:%d failed: %s", self.host, self.port, err);
			defer why.free(self.allocator);
			self.mu.@in_lock() { fail_channel_locked(self, grpc::StatusCode.UNAVAILABLE, why); };
			return;
		}
	}
	else if (catch err = client.connect_tcp(self.allocator, self.host, self.port, self.connect_timeout_ms))
	{
		String why = string::format(self.allocator, "connect %s:%d failed: %s", self.host, self.port, err);
		defer why.free(self.allocator);
		self.mu.@in_lock() { fail_channel_locked(self, grpc::StatusCode.UNAVAILABLE, why); };
		return;
	}
	defer client.free();

	self.mu.@in_lock()
	{
		if (@atomic_load(self.stop_requested) == 0) self.state = READY;
	};

	List {IoActiveCall} active;
	active.init(self.allocator);
	defer active.free();

	List {GrpcCmd} local_cmds;
	local_cmds.init(self.allocator);
	defer
	{
		foreach (&cmd : local_cmds) cmd.free(self.allocator);
		local_cmds.free();
	}

	while (@atomic_load(self.stop_requested) == 0)
	{
		// 1. Move queued commands out under the lock so socket I/O never holds mu.
		self.mu.@in_lock()
		{
			foreach (cmd : self.cmds) local_cmds.push(cmd);
			self.cmds.clear();
		};

		// 2. Execute commands on GrpcClient.
		bool conn_broken = false;
		foreach (&cmd : local_cmds)
		{
			defer cmd.free(self.allocator);
			if (conn_broken)
			{
				if (cmd.kind == START_UNARY)
				{
					self.mu.@in_lock()
					{
						self.completed_unary.push({
							.call_id = cmd.call_id,
							.status = grpc::StatusCode.UNAVAILABLE,
							.message = ((String)"connection closed").copy(self.allocator),
						});
					};
				}
				continue;
			}

			switch (cmd.kind)
			{
				case START_UNARY:
					h2::StreamId? sid = client.start_unary(cmd.method, cmd.payload);
					if (catch sid)
					{
						conn_broken = true;
						self.mu.@in_lock()
						{
							self.completed_unary.push({
								.call_id = cmd.call_id,
								.status = grpc::StatusCode.UNAVAILABLE,
								.message = ((String)"connection closed").copy(self.allocator),
							});
						};
					}
					else
					{
						active.push({
							.call_id = cmd.call_id,
							.stream_id = sid,
							.is_unary = true,
							.started = clock::now(),
							.timeout_ms = cmd.timeout_ms > 0 ? cmd.timeout_ms : 5000,
						});
					}

				case OPEN_BIDI:
					h2::StreamId? sid = client.open_bidi(cmd.method);
					if (catch sid)
					{
						conn_broken = true;
					}
					else
					{
						active.push({
							.call_id = cmd.call_id,
							.stream_id = sid,
							.is_unary = false,
						});
					}

				case SEND_MSG:
					sz idx = find_active_call(&active, cmd.call_id);
					if (idx >= 0)
					{
						if (catch client.send_message(active[idx].stream_id, cmd.payload))
						{
							conn_broken = true;
						}
					}

				case HALF_CLOSE:
					sz idx = find_active_call(&active, cmd.call_id);
					if (idx >= 0)
					{
						if (catch client.half_close(active[idx].stream_id))
						{
							conn_broken = true;
						}
					}

				case CANCEL:
					sz idx = find_active_call(&active, cmd.call_id);
					if (idx >= 0)
					{
						client.cancel(active[idx].stream_id);
						active.remove_at(idx);
					}
					self.mu.@in_lock()
					{
						if (GrpcBidiMailbox* mb = find_mailbox_locked(self, cmd.call_id))
						{
							if (!mb.closed)
							{
								mb.closed = true;
								mb.status = grpc::StatusCode.CANCELLED;
							}
						}
					};
			}
		}
		local_cmds.clear();

		// 3. Drive HTTP/2 socket I/O (short poll so new outbound commands wake within <= 2 ms).
		if (!conn_broken)
		{
			if (catch client.step(2)) conn_broken = true;
		}

		// 4. Drain completed unary RPCs and inbound bidi frames.
		for (sz i = 0; i < active.len();)
		{
			IoActiveCall* call = active.get_ref(i);
			if (call.is_unary)
			{
				grpc::UnaryResponse? resp = client.poll_unary(call.stream_id, self.allocator);
				if (try done = resp)
				{
					uint cid = call.call_id;
					active.remove_at(i);
					self.mu.@in_lock()
					{
						self.completed_unary.push({
							.call_id = cid,
							.status = done.status,
							.message = done.message,
							.payload = done.payload,
						});
					};
					continue;
				}
				fault poll_err = @catch(resp);
				if (poll_err != grpc::NO_MESSAGE)
				{
					uint cid = call.call_id;
					client.close_stream(call.stream_id);
					active.remove_at(i);
					self.mu.@in_lock()
					{
						self.completed_unary.push({
							.call_id = cid,
							.status = grpc::StatusCode.INTERNAL,
							.message = ((String)"malformed gRPC response").copy(self.allocator),
						});
					};
					continue;
				}
				if (call.started.to_now().to_ms() >= call.timeout_ms)
				{
					uint cid = call.call_id;
					client.cancel(call.stream_id);
					active.remove_at(i);
					self.mu.@in_lock()
					{
						self.completed_unary.push({
							.call_id = cid,
							.status = grpc::StatusCode.DEADLINE_EXCEEDED,
							.message = ((String)"unary RPC deadline exceeded").copy(self.allocator),
						});
					};
					continue;
				}
				i++;
				continue;
			}

			// Bidirectional stream: drain all complete messages ready in client rx_buf.
			bool stream_done = false;
			grpc::StatusCode end_code = grpc::StatusCode.OK;
			String end_msg = "";
			while (true)
			{
				char[]? frame = client.recv_message(call.stream_id, self.allocator);
				if (catch err = frame)
				{
					if (err == grpc::NO_MESSAGE) break;
					stream_done = true;
					if (err == grpc::STREAM_EOF)
					{
						if (try st = client.stream_status(call.stream_id))
						{
							end_code = st.code;
							if (st.message.len > 0) end_msg = st.message.copy(self.allocator);
						}
					}
					else
					{
						end_code = grpc::StatusCode.INTERNAL;
						end_msg = ((String)"malformed stream frame").copy(self.allocator);
					}
					break;
				}

				self.mu.@in_lock()
				{
					if (GrpcBidiMailbox* mb = find_mailbox_locked(self, call.call_id))
					{
						if (mb.rx_frames.len() >= GRPC_MAX_INBOUND_FRAMES)
						{
							char[] dropped = mb.rx_frames[0];
							if (dropped.len > 0) alloc::free(self.allocator, dropped.ptr);
							mb.rx_frames.remove_at(0);
						}
						mb.rx_frames.push(frame);
					}
					else if (frame.len > 0)
					{
						alloc::free(self.allocator, frame.ptr);
					}
				};
			}

			if (stream_done)
			{
				uint cid = call.call_id;
				client.close_stream(call.stream_id);
				active.remove_at(i);
				self.mu.@in_lock()
				{
					if (GrpcBidiMailbox* mb = find_mailbox_locked(self, cid))
					{
						mb.closed = true;
						mb.status = end_code;
						if (end_msg.len > 0)
						{
							if (mb.message.len > 0) mb.message.free(self.allocator);
							mb.message = end_msg;
							end_msg = "";
						}
					}
				};
				if (end_msg.len > 0) end_msg.free(self.allocator);
				continue;
			}
			i++;
		}

		if (conn_broken || client.is_closed())
		{
			fail_active_calls(self, &active, grpc::StatusCode.UNAVAILABLE, "connection closed");
			return;
		}
	}

	fail_active_calls(self, &active, grpc::StatusCode.CANCELLED, "channel closed");
}

<* Stop a channel's background thread, join it, and release all channel memory. *>
fn void GrpcChannel.destroy(&self)
{
	@atomic_store(self.stop_requested, 1);
	if (self.spawned)
	{
		(void)self.thread.join();
		self.spawned = false;
	}
	foreach (&cmd : self.cmds) cmd.free(self.allocator);
	self.cmds.free();
	foreach (&res : self.completed_unary) res.free(self.allocator);
	self.completed_unary.free();
	foreach (&mb : self.mailboxes) mb.free(self.allocator);
	self.mailboxes.free();
	if (self.last_error.len > 0) self.last_error.free(self.allocator);
	if (self.host.len > 0) self.host.free(self.allocator);
	if (self.ca_pem.len > 0) self.ca_pem.free(self.allocator);
	if (self.server_name.len > 0) self.server_name.free(self.allocator);
	self.mu.destroy();
	alloc::free(self.allocator, self);
}

<*
 Settle any completed unary RPC promises on the JS thread without blocking.

 Called from `drain_frame_jobs()` once per frame and from `wait_for_grpc()` when a
 one-shot script is awaiting a unary call.

 @return `True when at least one unary promise settled.`
*>
fn bool JsRuntime.step_grpc(&self)
{
	bool settled_any = false;

	foreach (ch : self.grpc_channels)
	{
		List {GrpcUnaryResult} ready;
		ready.init(mem);
		defer
		{
			foreach (&r : ready) r.free(ch.allocator);
			ready.free();
		}

		ch.mu.@in_lock()
		{
			foreach (r : ch.completed_unary) ready.push(r);
			ch.completed_unary.clear();
		};

		foreach (&r : ready)
		{
			for (sz i = 0; i < self.grpc_unaries.len(); i++)
			{
				PendingGrpcUnary p = self.grpc_unaries[i];
				if (p.channel_id != ch.id || p.call_id != r.call_id) continue;
				self.grpc_unaries.remove_at(i);
				defer self.js.drop(&p.resolve);
				defer self.js.drop(&p.reject);

				js::Value? obj = self.js.object();
				if (try res = obj)
				{
					(void)self.js.set(res, "status", js::integer((int)(uint)r.status));
					(void)self.js.set(res, "statusName", self.js.string(grpc::status_name(r.status)) ?? js::UNDEFINED);
					(void)self.js.set(res, "message", self.js.string(r.message) ?? js::UNDEFINED);
					(void)self.js.set(res, "buffer", self.js.buffer_copy(r.payload) ?? js::UNDEFINED);
					js::Value[1] args = { res };
					if (catch self.js.call(self.js.held(p.resolve), js::UNDEFINED, &args)) self.js.take_exception();
				}
				settled_any = true;
				break;
			}
		}
	}

	return settled_any;
}

<*
 Wait until at least one awaited unary gRPC call settles (for top-level `await` scripts),
 respecting the script wall-clock budget.

 @return `True when a unary promise settled.`
*>
fn bool JsRuntime.wait_for_grpc(&self)
{
	if (self.grpc_unaries.len() == 0) return false;
	while (!self.step_grpc())
	{
		if (self.grpc_unaries.len() == 0) return false;
		if (self.budget_ns > 0 && (long)self.started.to_now() >= self.budget_ns)
		{
			self.timed_out = true;
			return false;
		}
		thread::sleep_ms(1);
	}
	return true;
}

<* Resolve any still-pending unary promises for channel_id with CANCELLED, then remove them. *>
fn void cancel_channel_unaries(JsRuntime* self, uint channel_id, String reason) @local
{
	List {PendingGrpcUnary} pending;
	pending.init(mem);
	defer pending.free();

	for (sz i = 0; i < self.grpc_unaries.len();)
	{
		if (self.grpc_unaries[i].channel_id != channel_id)
		{
			i++;
			continue;
		}
		pending.push(self.grpc_unaries[i]);
		self.grpc_unaries.remove_at(i);
	}

	foreach (&p : pending)
	{
		defer self.js.drop(&p.resolve);
		defer self.js.drop(&p.reject);
		js::Value? obj = self.js.object();
		if (try res = obj)
		{
			(void)self.js.set(res, "status", js::integer((int)(uint)grpc::StatusCode.CANCELLED));
			(void)self.js.set(res, "statusName", self.js.string("CANCELLED") ?? js::UNDEFINED);
			(void)self.js.set(res, "message", self.js.string(reason) ?? js::UNDEFINED);
			(void)self.js.set(res, "buffer", self.js.buffer_copy({ }) ?? js::UNDEFINED);
			js::Value[1] args = { res };
			if (catch self.js.call(self.js.held(p.resolve), js::UNDEFINED, &args)) self.js.take_exception();
		}
	}
}

<* Stop all gRPC worker threads, drop pending promise roots, and free all channels. *>
fn void JsRuntime.clear_grpc(&self)
{
	// Signal all threads to stop first so joins do not serialize across channels.
	foreach (ch : self.grpc_channels) @atomic_store(ch.stop_requested, 1);

	foreach (&p : self.grpc_unaries)
	{
		self.js.drop(&p.resolve);
		self.js.drop(&p.reject);
	}
	self.grpc_unaries.free();

	foreach (ch : self.grpc_channels) ch.destroy();
	self.grpc_channels.free();
}

// ============================================================================
// JS host verb implementations
// ============================================================================

<* `grpcTlsSupported()` — true when the engine was compiled with `-D GRPC_TLS`. *>
fn bool js_grpc_tls_supported(JsRuntime* self @unused) => grpc::transport::TLS_ENABLED;

<*
 `grpcConnect(host, port, connectTimeoutMs, useTls, caPem, serverName, insecureSkipVerify)` —
 spawn a background gRPC channel (h2c, or TLS 1.3/1.2 + ALPN "h2" when `-D GRPC_TLS` is enabled) and return its id.

 @return? js::THREW
*>
fn uint? js_grpc_connect(
	JsRuntime* self,
	String host,
	int port,
	int connect_timeout_ms,
	bool use_tls,
	String ca_pem,
	String server_name,
	bool insecure_skip_verify)
{
	if (host.len == 0) return self.js.fail("three.grpc.connect: host must not be empty")~;
	if (port <= 0 || port > 65535) return self.js.fail("three.grpc.connect: port must be in 1..65535")~;
	if (use_tls && !grpc::transport::TLS_ENABLED)
	{
		return self.js.fail("three.grpc.connect: TLS is not enabled in this build (rebuild with -D GRPC_TLS)")~;
	}

	GrpcChannel* ch = alloc::new(mem, GrpcChannel);
	*ch = {
		.id = ++self.next_grpc_channel_id,
		.allocator = mem,
		.host = host.copy(mem),
		.port = port,
		.connect_timeout_ms = connect_timeout_ms > 0 ? (long)connect_timeout_ms : 5000,
		.use_tls = use_tls,
		.ca_pem = ca_pem.len > 0 ? ca_pem.copy(mem) : "",
		.server_name = server_name.len > 0 ? server_name.copy(mem) : "",
		.insecure_skip_verify = insecure_skip_verify,
		.state = CONNECTING,
	};
	ch.cmds.init(mem);
	ch.completed_unary.init(mem);
	ch.mailboxes.init(mem);
	if (catch err = ch.mu.init())
	{
		ch.cmds.free();
		ch.completed_unary.free();
		ch.mailboxes.free();
		ch.host.free(mem);
		if (ch.ca_pem.len > 0) ch.ca_pem.free(mem);
		if (ch.server_name.len > 0) ch.server_name.free(mem);
		alloc::free(mem, ch);
		return self.js.fail("three.grpc.connect: mutex init failed: %s", err)~;
	}

	if (catch err = ch.thread.create(&grpc_io_main, ch))
	{
		ch.destroy();
		return self.js.fail("three.grpc.connect: could not spawn I/O thread: %s", err)~;
	}
	ch.spawned = true;
	self.grpc_channels.push(ch);
	return ch.id;
}

<*
 `grpcChannelInfo(channelId)` — snapshot channel state and last transport error.

 @return? js::THREW
*>
fn js::Value? js_grpc_channel_info(JsRuntime* self, uint channel_id)
{
	js::Value obj = self.js.object()!;
	GrpcChannel* ch = find_grpc_channel(self, channel_id);
	if (ch == null)
	{
		self.js.set(obj, "state", self.js.string("closed")!)!;
		self.js.set(obj, "error", self.js.string("")!)!;
		return obj;
	}
	GrpcChannelState st = CLOSED;
	String err_copy = "";
	ch.mu.@in_lock()
	{
		st = ch.state;
		if (ch.last_error.len > 0) err_copy = ch.last_error.copy(tmem);
	};
	self.js.set(obj, "state", self.js.string(channel_state_label(st))!)!;
	self.js.set(obj, "error", self.js.string(err_copy)!)!;
	return obj;
}

<* `grpcClose(channelId)` — stop one channel's I/O thread and release its resources. *>
fn void js_grpc_close(JsRuntime* self, uint channel_id)
{
	for (sz i = 0; i < self.grpc_channels.len(); i++)
	{
		if (self.grpc_channels[i].id != channel_id) continue;
		GrpcChannel* ch = self.grpc_channels[i];
		self.grpc_channels.remove_at(i);
		ch.destroy();
		cancel_channel_unaries(self, channel_id, "channel closed");
		return;
	}
}

<* `grpcCloseAll()` — close every open channel (called by `three.reset()`). *>
fn void js_grpc_close_all(JsRuntime* self)
{
	foreach (ch : self.grpc_channels) @atomic_store(ch.stop_requested, 1);
	while (self.grpc_channels.len() > 0)
	{
		GrpcChannel* ch = self.grpc_channels[0];
		uint cid = ch.id;
		self.grpc_channels.remove_at(0);
		ch.destroy();
		cancel_channel_unaries(self, cid, "three.reset() closed channel");
	}
}

<*
 `grpcUnary(channelId, method, payload, timeoutMs, onDone, onFail)` — queue a unary RPC.

 @return? js::THREW
*>
fn void? js_grpc_unary(JsRuntime* self, uint channel_id, String method, char[] payload, int timeout_ms, js::Value resolve, js::Value reject)
{
	if (method.len < 2 || method[0] != '/')
	{
		return self.js.fail("three.grpc: method must start with '/' (e.g. '/pkg.Service/Method')")~;
	}
	if (!resolve.is_function() || !reject.is_function())
	{
		return self.js.fail("grpcUnary wants promise resolve and reject functions")~;
	}

	GrpcChannel* ch = find_grpc_channel(self, channel_id);
	if (ch == null)
	{
		js::Value obj = self.js.object()!;
		self.js.set(obj, "status", js::integer((int)(uint)grpc::StatusCode.UNAVAILABLE))!;
		self.js.set(obj, "statusName", self.js.string("UNAVAILABLE")!)!;
		self.js.set(obj, "message", self.js.string("channel is closed")!)!;
		self.js.set(obj, "buffer", self.js.buffer_copy({ })!)!;
		js::Value[1] args = { obj };
		if (catch self.js.call(resolve, js::UNDEFINED, &args)) self.js.take_exception();
		return;
	}

	uint call_id = 0;
	bool queue_full = false;
	ch.mu.@in_lock()
	{
		call_id = ++ch.next_call_id;
		if (ch.state == CLOSED)
		{
			String detail = ch.last_error.len > 0 ? ch.last_error : "channel is closed";
			ch.completed_unary.push({
				.call_id = call_id,
				.status = grpc::StatusCode.UNAVAILABLE,
				.message = detail.copy(ch.allocator),
			});
		}
		else if (ch.cmds.len() >= GRPC_MAX_OUTBOUND_CMDS)
		{
			queue_full = true;
		}
		else
		{
			ch.cmds.push({
				.kind = START_UNARY,
				.call_id = call_id,
				.method = method.copy(ch.allocator),
				.payload = copy_bytes(ch.allocator, payload),
				.timeout_ms = timeout_ms > 0 ? (long)timeout_ms : 5000,
			});
		}
	};

	if (queue_full)
	{
		return self.js.fail("three.grpc: outbound queue full")~;
	}

	self.grpc_unaries.push({
		.channel_id = channel_id,
		.call_id = call_id,
		.resolve = self.js.hold(resolve),
		.reject = self.js.hold(reject),
	});
}

<*
 `grpcBidiOpen(channelId, method)` — open a bidirectional stream and return its callId.

 @return? js::THREW
*>
fn uint? js_grpc_bidi_open(JsRuntime* self, uint channel_id, String method)
{
	if (method.len < 2 || method[0] != '/')
	{
		return self.js.fail("three.grpc: method must start with '/' (e.g. '/pkg.Service/Method')")~;
	}
	GrpcChannel* ch = find_grpc_channel(self, channel_id);
	if (ch == null) return self.js.fail("three.grpc: channel is closed")~;

	uint call_id = 0;
	bool queue_full = false;
	ch.mu.@in_lock()
	{
		call_id = ++ch.next_call_id;
		GrpcBidiMailbox mb = { .call_id = call_id, .status = grpc::StatusCode.OK };
		mb.rx_frames.init(ch.allocator);

		if (ch.state == CLOSED)
		{
			mb.closed = true;
			mb.status = grpc::StatusCode.UNAVAILABLE;
			String detail = ch.last_error.len > 0 ? ch.last_error : "channel is closed";
			mb.message = detail.copy(ch.allocator);
			ch.mailboxes.push(mb);
		}
		else if (ch.cmds.len() >= GRPC_MAX_OUTBOUND_CMDS)
		{
			mb.free(ch.allocator);
			queue_full = true;
		}
		else
		{
			ch.mailboxes.push(mb);
			ch.cmds.push({
				.kind = OPEN_BIDI,
				.call_id = call_id,
				.method = method.copy(ch.allocator),
			});
		}
	};

	if (queue_full) return self.js.fail("three.grpc: outbound queue full")~;
	return call_id;
}

<* `grpcBidiSend(channelId, callId, payload)` — enqueue one message on a bidi stream. *>
fn bool js_grpc_bidi_send(JsRuntime* self, uint channel_id, uint call_id, char[] payload)
{
	GrpcChannel* ch = find_grpc_channel(self, channel_id);
	if (ch == null) return false;

	bool queued = false;
	ch.mu.@in_lock()
	{
		if (ch.state != CLOSED && ch.cmds.len() < GRPC_MAX_OUTBOUND_CMDS)
		{
			if (GrpcBidiMailbox* mb = find_mailbox_locked(ch, call_id))
			{
				if (!mb.closed)
				{
					ch.cmds.push({
						.kind = SEND_MSG,
						.call_id = call_id,
						.payload = copy_bytes(ch.allocator, payload),
					});
					queued = true;
				}
			}
		}
	};
	return queued;
}

<* `grpcBidiHalfClose(channelId, callId)` — send END_STREAM on a bidi stream. *>
fn bool js_grpc_bidi_half_close(JsRuntime* self, uint channel_id, uint call_id)
{
	GrpcChannel* ch = find_grpc_channel(self, channel_id);
	if (ch == null) return false;

	bool queued = false;
	ch.mu.@in_lock()
	{
		if (ch.state != CLOSED && ch.cmds.len() < GRPC_MAX_OUTBOUND_CMDS)
		{
			if (find_mailbox_locked(ch, call_id) != null)
			{
				ch.cmds.push({ .kind = HALF_CLOSE, .call_id = call_id });
				queued = true;
			}
		}
	};
	return queued;
}

<* `grpcBidiCancel(channelId, callId)` — cancel a bidi stream with RST_STREAM(CANCEL). *>
fn void js_grpc_bidi_cancel(JsRuntime* self, uint channel_id, uint call_id)
{
	GrpcChannel* ch = find_grpc_channel(self, channel_id);
	if (ch == null) return;

	ch.mu.@in_lock()
	{
		if (ch.state != CLOSED && ch.cmds.len() < GRPC_MAX_OUTBOUND_CMDS)
		{
			ch.cmds.push({ .kind = CANCEL, .call_id = call_id });
		}
		if (GrpcBidiMailbox* mb = find_mailbox_locked(ch, call_id))
		{
			if (!mb.closed)
			{
				mb.closed = true;
				mb.status = grpc::StatusCode.CANCELLED;
			}
		}
	};
}

<*
 `grpcBidiPoll(channelId, callId)` — drain all inbound message frames as an Array of ArrayBuffers.

 @return? js::THREW
*>
fn js::Value? js_grpc_bidi_poll(JsRuntime* self, uint channel_id, uint call_id)
{
	js::Value out = self.js.array()!;
	GrpcChannel* ch = find_grpc_channel(self, channel_id);
	if (ch == null) return out;

	List {char[]} drained;
	drained.init(mem);
	defer
	{
		foreach (frame : drained)
		{
			if (frame.len > 0) alloc::free(ch.allocator, frame.ptr);
		}
		drained.free();
	}

	ch.mu.@in_lock()
	{
		if (GrpcBidiMailbox* mb = find_mailbox_locked(ch, call_id))
		{
			foreach (frame : mb.rx_frames) drained.push(frame);
			mb.rx_frames.clear();
		}
	};

	foreach (frame : drained)
	{
		js::Value buf = self.js.buffer_copy(frame)!;
		self.js.push(out, buf);
	}
	return out;
}

<*
 `grpcBidiState(channelId, callId)` — inspect whether a bidi stream has closed and its status.

 @return? js::THREW
*>
fn js::Value? js_grpc_bidi_state(JsRuntime* self, uint channel_id, uint call_id)
{
	js::Value obj = self.js.object()!;
	GrpcChannel* ch = find_grpc_channel(self, channel_id);
	if (ch == null)
	{
		self.js.set(obj, "closed", js::boolean(true))!;
		self.js.set(obj, "status", js::integer((int)(uint)grpc::StatusCode.UNAVAILABLE))!;
		self.js.set(obj, "statusName", self.js.string("UNAVAILABLE")!)!;
		self.js.set(obj, "message", self.js.string("channel is closed")!)!;
		return obj;
	}

	bool closed = true;
	grpc::StatusCode code = grpc::StatusCode.NOT_FOUND;
	String msg_copy = "";
	ch.mu.@in_lock()
	{
		if (GrpcBidiMailbox* mb = find_mailbox_locked(ch, call_id))
		{
			closed = mb.closed;
			code = mb.status;
			if (mb.message.len > 0) msg_copy = mb.message.copy(tmem);
		}
	};

	self.js.set(obj, "closed", js::boolean(closed))!;
	self.js.set(obj, "status", closed ? js::integer((int)(uint)code) : js::NULL)!;
	self.js.set(obj, "statusName", closed ? self.js.string(grpc::status_name(code))! : js::NULL)!;
	self.js.set(obj, "message", self.js.string(msg_copy)!)!;
	return obj;
}

<* `grpcBidiDrop(channelId, callId)` — discard a stream's mailbox once finished. *>
fn void js_grpc_bidi_drop(JsRuntime* self, uint channel_id, uint call_id)
{
	GrpcChannel* ch = find_grpc_channel(self, channel_id);
	if (ch == null) return;

	ch.mu.@in_lock()
	{
		for (sz i = 0; i < ch.mailboxes.len(); i++)
		{
			if (ch.mailboxes[i].call_id != call_id) continue;
			ch.mailboxes.get_ref(i).free(ch.allocator);
			ch.mailboxes.remove_at(i);
			break;
		}
	};
}
