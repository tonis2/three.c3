<*
 `three.grpc` — generic gRPC over HTTP/2 binding tests.

	`c3c test --test-noleak --test-filter three_tests::grpc`

 Spins up a real `grpc::GrpcServer` on `127.0.0.1:0` and drives `three.grpc` from
 JavaScript through `JsRuntime`: address validation, unary RPCs (OK, custom error,
 UNIMPLEMENTED), poll-driven bidirectional streaming inside the frame loop, clean
 reconnect after server drop, and `three.reset()` cleanup.
*>
module three_tests::grpc;

import three;
import grpc;
import grpc::h2;
import grpc::transport;
import std::core::test;
import std::io;
import std::thread;

// Test-only ECDSA P-256 CA + localhost/127.0.0.1 server certificate (valid 2026-2056).
const String TEST_CA_PEM @feat(GRPC_TLS) =
	"-----BEGIN CERTIFICATE-----\n"
	"MIIBmjCCAUGgAwIBAgIUUX5EielEHtMPj2CX1Gi9obV5X0QwCgYIKoZIzj0EAwIw\n"
	"GjEYMBYGA1UEAwwPZ3JwYy1jMy10ZXN0LWNhMCAXDTI2MTIwNjE4MTQzMVoYDzIw\n"
	"NTYxMTI4MTgxNDMxWjAaMRgwFgYDVQQDDA9ncnBjLWMzLXRlc3QtY2EwWTATBgcq\n"
	"hkjOPQIBBggqhkjOPQMBBwNCAATNGiGg05JhTHuQS+V2dz7eUPMCLLgB2gcvLd9i\n"
	"lKOKwNCpvhysj64glmva6NpCcD58z5gFTOP3QGt4ozIQhThio2MwYTAdBgNVHQ4E\n"
	"FgQU68eWuz+ls2sNcl5vc19ZO/Q0qCUwHwYDVR0jBBgwFoAU68eWuz+ls2sNcl5v\n"
	"c19ZO/Q0qCUwDwYDVR0TAQH/BAUwAwEB/zAOBgNVHQ8BAf8EBAMCAQYwCgYIKoZI\n"
	"zj0EAwIDRwAwRAIgJ1KmnVa2LMtW0tOGEsWVFg3rkSy7CQled311XjajFnQCIGcK\n"
	"0oeFY2hlmSMhqLKPGcG74QW9Y0kAOTmADFGlLdDF\n"
	"-----END CERTIFICATE-----\n";

const String TEST_SRV_CERT_PEM @feat(GRPC_TLS) =
	"-----BEGIN CERTIFICATE-----\n"
	"MIIBwTCCAWigAwIBAgIUfzjesa1tGVckbWcaGiiLhjgF5sYwCgYIKoZIzj0EAwIw\n"
	"GjEYMBYGA1UEAwwPZ3JwYy1jMy10ZXN0LWNhMCAXDTI2MTIwNjE4MTQzMVoYDzIw\n"
	"NTYxMTI4MTgxNDMxWjAUMRIwEAYDVQQDDAlsb2NhbGhvc3QwWTATBgcqhkjOPQIB\n"
	"BggqhkjOPQMBBwNCAAQtxYsbgrRLmZCF6saiVmNCffEc5t7rl4BgZ4S3Y/kcMkpv\n"
	"jg/rzFVBn1chAV2QKnkPrIl0HK26YE/SZbqe0L6Ao4GPMIGMMAkGA1UdEwQCMAAw\n"
	"DgYDVR0PAQH/BAQDAgeAMBMGA1UdJQQMMAoGCCsGAQUFBwMBMBoGA1UdEQQTMBGC\n"
	"CWxvY2FsaG9zdIcEfwAAATAdBgNVHQ4EFgQUlJieLLYwFxDgMmxUG01lvJfETS0w\n"
	"HwYDVR0jBBgwFoAU68eWuz+ls2sNcl5vc19ZO/Q0qCUwCgYIKoZIzj0EAwIDRwAw\n"
	"RAIgZd35hGQ+1qo/BmamhiR21ssxii9Z1JAdOV9fHNm1kl0CIBIBw4gQe8uvs2UC\n"
	"NoSAI6QNGd8FJ4iyhANTNPA+0j23\n"
	"-----END CERTIFICATE-----\n";

const String TEST_SRV_KEY_PEM @feat(GRPC_TLS) =
	"-----BEGIN EC PRIVATE KEY-----\n"
	"MHcCAQEEIB0a3LpdUa7jW2OQTlhh3d7Pahb0nRmI4QOLX5jcPlB+oAoGCCqGSM49\n"
	"AwEHoUQDQgAELcWLG4K0S5mQherGolZjQn3xHObe65eAYGeEt2P5HDJKb44P68xV\n"
	"QZ9XIQFdkCp5D6yJdBytumBP0mW6ntC+gA==\n"
	"-----END EC PRIVATE KEY-----\n";

const String TEST_OTHER_CA_PEM @feat(GRPC_TLS) =
	"-----BEGIN CERTIFICATE-----\n"
	"MIIBnTCCAUOgAwIBAgIUMVHZcZIEz1O7ZuH6fFmrj3fiz80wCgYIKoZIzj0EAwIw\n"
	"GzEZMBcGA1UEAwwQZ3JwYy1jMy1vdGhlci1jYTAgFw0yNjEyMDYxODE0MzFaGA8y\n"
	"MDU2MTEyODE4MTQzMVowGzEZMBcGA1UEAwwQZ3JwYy1jMy1vdGhlci1jYTBZMBMG\n"
	"ByqGSM49AgEGCCqGSM49AwEHA0IABOBDQSZthvd9ul7vCG9RJYMsPHZnsPTLZM6d\n"
	"hclJeqyjQTFeWmJjKT8Lz1SRERprv68VaNLb34UTeuQHTQaC02ajYzBhMB0GA1Ud\n"
	"DgQWBBQBuWZTsiqEkrYj/2OPNwk4+dJkWzAfBgNVHSMEGDAWgBQBuWZTsiqEkrYj\n"
	"/2OPNwk4+dJkWzAPBgNVHRMBAf8EBTADAQH/MA4GA1UdDwEB/wQEAwIBBjAKBggq\n"
	"hkjOPQQDAgNIADBFAiADuwQ9WGerfJ6F7mIUSdoKu7kfcAU3H5hAwVbKNF6VSwIh\n"
	"AK829YebGh5zpwQDu+vN14otPH74gNR+KHDV4uRr7msb\n"
	"-----END CERTIFICATE-----\n";

<* Echoes unary payload bytes with a 1-byte prefix 0xAA. *>
struct EchoUnary (UnaryHandler)
{
	int calls;
}

fn GrpcStatus EchoUnary.handle(&self, String method @unused, char[] req_payload, ByteWriter* resp_out) @dynamic
{
	self.calls++;
	(void)resp_out.write_byte(0xAA);
	if (req_payload.len > 0) (void)resp_out.write(req_payload);
	return grpc::status_ok();
}

<* Always returns PERMISSION_DENIED with a percent-encoded detail string. *>
struct DenyUnary (UnaryHandler)
{
	int calls;
}

fn GrpcStatus DenyUnary.handle(&self, String method @unused, char[] req_payload @unused, ByteWriter* resp_out @unused) @dynamic
{
	self.calls++;
	return grpc::status_err(StatusCode.PERMISSION_DENIED, "denied 100%");
}

<* Echoes every bidi message back with its 1-based sequence byte prepended. *>
struct EchoBidi (BidiHandler)
{
	int count;
}

fn void EchoBidi.on_open(&self, GrpcServer* srv @unused, ConnId conn_id @unused, StreamId stream_id @unused, String method @unused) @dynamic {}

fn void EchoBidi.on_message(&self, GrpcServer* srv, ConnId conn_id, StreamId stream_id, char[] payload) @dynamic
{
	self.count++;
	ByteWriter out;
	out.init(mem, payload.len + 1);
	defer (void)out.destroy();
	(void)out.write_byte((char)self.count);
	if (payload.len > 0) (void)out.write(payload);
	(void)srv.send_stream_message(conn_id, stream_id, out.array_view());
}

fn void EchoBidi.on_half_close(&self, GrpcServer* srv, ConnId conn_id, StreamId stream_id) @dynamic
{
	(void)srv.finish_stream(conn_id, stream_id, StatusCode.OK, "done");
}

fn void EchoBidi.on_close(&self, GrpcServer* srv @unused, ConnId conn_id @unused, StreamId stream_id @unused) @dynamic {}

struct GrpcTestServer
{
	Allocator allocator;
	GrpcServer srv;
	EchoUnary echo;
	DenyUnary deny;
	EchoBidi bidi;
	Thread thread;
	int stop;
	ushort port;
}

fn int grpc_test_server_main(void* arg) @local
{
	GrpcTestServer* ts = (GrpcTestServer*)arg;
	mem::@scoped(ts.allocator)
	{
		@pool_init(mem, 64 * 1024)
		{
			while (@atomic_load(ts.stop) == 0)
			{
				ts.srv.poll_once(2);
			}
		};
	};
	return 0;
}

fn void GrpcTestServer.start(&self)
{
	self.allocator = mem;
	self.srv.init(mem, "127.0.0.1", 0)!!;
	self.srv.register_unary("/test.Echo/Ping", &self.echo);
	self.srv.register_unary("/test.Echo/Fail", &self.deny);
	self.srv.register_bidi("/test.Echo/Stream", &self.bidi);
	self.port = self.srv.local_port()!!;
	self.stop = 0;
	self.thread.create(&grpc_test_server_main, self)!!;
}

fn void GrpcTestServer.start_tls(&self) @feat(GRPC_TLS)
{
	self.allocator = mem;
	self.srv.init_tls(mem, "127.0.0.1", 0, {
		.cert_pem = TEST_SRV_CERT_PEM,
		.key_pem = TEST_SRV_KEY_PEM,
	})!!;
	self.srv.register_unary("/test.Echo/Ping", &self.echo);
	self.srv.register_unary("/test.Echo/Fail", &self.deny);
	self.srv.register_bidi("/test.Echo/Stream", &self.bidi);
	self.port = self.srv.local_port()!!;
	self.stop = 0;
	self.thread.create(&grpc_test_server_main, self)!!;
}

fn void GrpcTestServer.shutdown(&self)
{
	@atomic_store(self.stop, 1);
	(void)self.thread.join();
	self.srv.free();
}

fn void address_and_tls_validation() @test
{
	three::JsRuntime run;
	run.open(null)!!;
	defer run.close();

	three::RunResult res = run.run(`
		const errs = [];
		const cases = [
			['', {}],
			['localhost', {}],
			['localhost:99999', {}],
			['127.0.0.1:443', { tls: true, caPem: 123 }],
			['127.0.0.1:443', { tls: true, serverName: 42 }],
		];
		if (!three.grpc.tlsSupported) {
			cases.push(['https://127.0.0.1:443', {}]);
			cases.push(['127.0.0.1:443', { tls: true }]);
		}
		for (const [addr, opts] of cases) {
			try {
				three.grpc.connect(addr, opts);
				errs.push('unexpected-ok:' + addr);
			} catch (e) {
				errs.push(String(e.message));
			}
		}
		return { tlsSupported: three.grpc.tlsSupported, errs };
	`);
	defer res.free();
	test::@check(res.ok, "validation script failed: %s", res.error);
	test::@check(!res.value.contains("unexpected-ok"), "all invalid inputs must fail: %s", res.value);
	$if $feat(GRPC_TLS):
		test::@check(res.value.contains("\"tlsSupported\":true"), "expected tlsSupported=true: %s", res.value);
	$else
		test::@check(res.value.contains("\"tlsSupported\":false"), "expected tlsSupported=false: %s", res.value);
		test::@check(res.value.contains("GRPC_TLS"), "expected -D GRPC_TLS hint when disabled: %s", res.value);
	$endif
}

fn void unary_rpc_and_error_status() @test
{
	GrpcTestServer ts;
	ts.start();
	defer ts.shutdown();

	three::JsRuntime run;
	run.open(null)!!;
	defer run.close();

	@pool()
	{
		String script = string::tformat(`
			const ch = three.grpc.connect('127.0.0.1:%d');
			try {
				const r1 = await ch.unary('/test.Echo/Ping', new Uint8Array([1, 2, 3, 4]));
				const r2 = await ch.unary('/test.Echo/Fail', new Uint8Array(0));
				const r3 = await ch.unary('/test.Echo/Unknown', new Uint8Array(0));
				return {
					state: ch.state,
					r1: { status: r1.status, name: r1.statusName, bytes: Array.from(r1.bytes) },
					r2: { status: r2.status, name: r2.statusName, msg: r2.message },
					r3: { status: r3.status, name: r3.statusName },
				};
			} finally {
				ch.close();
			}
		`, ts.port);

		three::RunResult res = run.run(script);
		defer res.free();
		test::@check(res.ok, "unary script failed: %s", res.error);
		test::@check(res.value.contains("\"state\":\"ready\""), "channel ready: %s", res.value);
		test::@check(res.value.contains("[170,1,2,3,4]"), "echoed bytes with 0xAA prefix: %s", res.value);
		test::@check(res.value.contains("\"status\":7") && res.value.contains("denied 100%"), "error status & decoded msg: %s", res.value);
		test::@check(res.value.contains("\"status\":12") && res.value.contains("UNIMPLEMENTED"), "unimplemented status: %s", res.value);
	};
}

macro @with_grpc_js(; @body(three::JsRuntime* run))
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

	@body(&runtime);
}

fn void bidi_streaming_over_frame_loop() @test
{
	GrpcTestServer ts;
	ts.start();
	defer ts.shutdown();

	@with_grpc_js(; three::JsRuntime* run)
	{
		@pool()
		{
			String setup = string::tformat(`
				globalThis.__ch = three.grpc.connect('127.0.0.1:%d');
				globalThis.__stream = __ch.bidi('/test.Echo/Stream');
				globalThis.__got = [];
				for (let i = 1; i <= 5; i++) {
					if (!__stream.send(new Uint8Array([i, i * 10]))) throw new Error('send failed');
				}
				__stream.halfClose();
				three.setAnimationLoop(() => {
					for (const msg of __stream.poll()) {
						__got.push(Array.from(msg));
					}
				});
			`, ts.port);

			three::RunResult r0 = run.run(setup);
			defer r0.free();
			test::@check(r0.ok, "bidi setup failed: %s", r0.error);

			// Pump frame loop without blocking; background I/O thread delivers frames asynchronously.
			for (int i = 0; i < 60; i++)
			{
				run.tick((double)(i + 1) * 16.0);
				thread::sleep_ms(2);
			}

			three::RunResult r1 = run.run(`
				const out = {
					got: __got,
					closed: __stream.closed,
					status: __stream.status,
					message: __stream.message,
				};
				__stream.dispose();
				__ch.close();
				return out;
			`);
			defer r1.free();
			test::@check(r1.ok, "bidi readback failed: %s", r1.error);
			test::@check(r1.value.contains("[[1,1,10],[2,2,20],[3,3,30],[4,4,40],[5,5,50]]"), "all 5 ordered frames: %s", r1.value);
			test::@check(r1.value.contains("\"closed\":true") && r1.value.contains("\"status\":0") && r1.value.contains("\"message\":\"done\""),
				"clean stream EOF and trailers: %s", r1.value);
		};
	};
}

fn void disconnect_and_reconnect_without_blocking() @test
{
	GrpcTestServer* ts1 = mem::new(GrpcTestServer);
	ts1.start();
	ushort port1 = ts1.port;

	@with_grpc_js(; three::JsRuntime* run)
	{
		@pool()
		{
			String s1 = string::tformat(`
				globalThis.__ch = three.grpc.connect('127.0.0.1:%d');
				const hs = await __ch.unary('/test.Echo/Ping', new Uint8Array([9]));
				if (hs.status !== 0) throw new Error('initial ping failed');
				globalThis.__st = __ch.bidi('/test.Echo/Stream');
				__st.send(new Uint8Array([7]));
				return hs.status;
			`, port1);
			three::RunResult r1 = run.run(s1);
			defer r1.free();
			test::@check(r1.ok, "initial connect failed: %s", r1.error);

			// Simulate server/Wi-Fi drop mid-stream.
			ts1.shutdown();
			mem::free(ts1);

			// Give I/O thread a moment to observe EOF without blocking JS frames.
			for (int i = 0; i < 40; i++)
			{
				run.tick((double)(i + 1) * 16.0);
				thread::sleep_ms(2);
			}

			// Bring up a fresh server and reconnect cleanly.
			GrpcTestServer ts2;
			ts2.start();
			defer ts2.shutdown();

			String s2 = string::tformat(`
				const droppedClosed = __st.closed;
				const droppedStatus = __st.status;
				__ch.close();

				const ch2 = three.grpc.connect('127.0.0.1:%d');
				try {
					const ping2 = await ch2.unary('/test.Echo/Ping', new Uint8Array([42]));
					return { droppedClosed, droppedStatus, reconnected: ping2.status === 0, bytes: Array.from(ping2.bytes) };
				} finally {
					ch2.close();
				}
			`, ts2.port);
			three::RunResult r2 = run.run(s2);
			defer r2.free();
			test::@check(r2.ok, "reconnect script failed: %s", r2.error);
			test::@check(r2.value.contains("\"droppedClosed\":true"), "stream observed drop: %s", r2.value);
			test::@check(r2.value.contains("\"droppedStatus\":14"), "UNAVAILABLE status on drop: %s", r2.value);
			test::@check(r2.value.contains("\"reconnected\":true") && r2.value.contains("[170,42]"), "reconnected cleanly: %s", r2.value);
		};
	};
}

fn void reset_closes_open_channels() @test
{
	GrpcTestServer ts;
	ts.start();
	defer ts.shutdown();

	@with_grpc_js(; three::JsRuntime* run)
	{
		@pool()
		{
			String script = string::tformat(`
				const ch = three.grpc.connect('127.0.0.1:%d');
				const r = await ch.unary('/test.Echo/Ping', new Uint8Array([1]));
				const st = ch.bidi('/test.Echo/Stream');
				three.reset();
				return { firstOk: r.status === 0, chState: ch.state, stClosed: st.closed };
			`, ts.port);
			three::RunResult res = run.run(script);
			defer res.free();
			test::@check(res.ok, "reset test failed: %s", res.error);
			test::@check(res.value.contains("\"firstOk\":true"), "first call ok: %s", res.value);
			test::@check(res.value.contains("\"chState\":\"closed\""), "channel closed on reset: %s", res.value);
			test::@check(res.value.contains("\"stClosed\":true"), "stream closed on reset: %s", res.value);
		};
	};
}

fn void tls_unary_bidi_and_cert_verification() @test @feat(GRPC_TLS)
{
	GrpcTestServer ts;
	ts.start_tls();
	defer ts.shutdown();

	@with_grpc_js(; three::JsRuntime* run)
	{
		@pool()
		{
			String script = string::tformat(`
				const caPem = %s;
				const otherCaPem = %s;

				// 1. Verified https:// channel: unary + bidi over TLS 1.3 + ALPN h2.
				const ch = three.grpc.connect('https://127.0.0.1:%d', { caPem });
				const u1 = await ch.unary('/test.Echo/Ping', new Uint8Array([9, 8, 7]));
				globalThis.__tlsCh = ch;
				globalThis.__tlsStream = ch.bidi('/test.Echo/Stream');
				globalThis.__tlsGot = [];
				__tlsStream.send(new Uint8Array([11, 22]));
				__tlsStream.send(new Uint8Array([33, 44]));
				__tlsStream.halfClose();
				three.setAnimationLoop(() => {
					for (const msg of __tlsStream.poll()) {
						__tlsGot.push(Array.from(msg));
					}
				});

				// 2. Untrusted CA must fail verification and surface TLS_VERIFY_FAILED.
				const badCa = three.grpc.connect('127.0.0.1:%d', { tls: true, caPem: otherCaPem });
				const uBadCa = await badCa.unary('/test.Echo/Ping', new Uint8Array([1]));
				const badCaErr = badCa.lastError;
				badCa.close();

				// 3. Wrong serverName must fail verification.
				const badHost = three.grpc.connect('127.0.0.1:%d', { tls: true, caPem, serverName: 'wrong.example' });
				const uBadHost = await badHost.unary('/test.Echo/Ping', new Uint8Array([1]));
				const badHostErr = badHost.lastError;
				badHost.close();

				// 4. Opt-in insecureSkipVerify connects without CA.
				const devCh = three.grpc.connect('127.0.0.1:%d', { tls: true, insecureSkipVerify: true });
				const uDev = await devCh.unary('/test.Echo/Ping', new Uint8Array([55]));
				devCh.close();

				return {
					u1Status: u1.status,
					u1Bytes: Array.from(u1.bytes),
					badCaStatus: uBadCa.status,
					badCaErr,
					badHostStatus: uBadHost.status,
					badHostErr,
					devOk: uDev.status === 0 && uDev.bytes[0] === 170 && uDev.bytes[1] === 55,
				};
			`,
				"`" +++ TEST_CA_PEM +++ "`",
				"`" +++ TEST_OTHER_CA_PEM +++ "`",
				ts.port, ts.port, ts.port, ts.port);

			three::RunResult r0 = run.run(script);
			defer r0.free();
			test::@check(r0.ok, "TLS script failed: %s", r0.error);
			test::@check(r0.value.contains("\"u1Status\":0") && r0.value.contains("[170,9,8,7]"), "verified TLS unary: %s", r0.value);
			test::@check(r0.value.contains("\"badCaStatus\":14") && r0.value.contains("TLS_VERIFY_FAILED"), "untrusted CA rejected: %s", r0.value);
			test::@check(r0.value.contains("\"badHostStatus\":14"), "wrong hostname rejected: %s", r0.value);
			test::@check(r0.value.contains("\"devOk\":true"), "insecureSkipVerify opt-in: %s", r0.value);

			for (int i = 0; i < 60; i++)
			{
				run.tick((double)(i + 1) * 16.0);
				thread::sleep_ms(2);
			}

			three::RunResult r1 = run.run(`
				const out = { got: __tlsGot, closed: __tlsStream.closed, status: __tlsStream.status };
				__tlsStream.dispose();
				__tlsCh.close();
				return out;
			`);
			defer r1.free();
			test::@check(r1.ok, "TLS bidi readback failed: %s", r1.error);
			test::@check(r1.value.contains("[[1,11,22],[2,33,44]]"), "TLS bidi frames: %s", r1.value);
			test::@check(r1.value.contains("\"closed\":true") && r1.value.contains("\"status\":0"), "TLS bidi clean EOF: %s", r1.value);
		};
	};
}
