// three.grpc — generic gRPC over HTTP/2 client transport.
//
// The native host runs HTTP/2 + HPACK + 5-byte gRPC framing on a dedicated
// background thread per channel so 72 Hz rendering never blocks on network I/O.
// Payloads are raw Protobuf Uint8Arrays; schemas live purely in game JS.

const H = globalThis.__three;
const EMPTY_BYTES = new Uint8Array(0);

export const GrpcStatus = Object.freeze({
	OK: 0,
	CANCELLED: 1,
	UNKNOWN: 2,
	INVALID_ARGUMENT: 3,
	DEADLINE_EXCEEDED: 4,
	NOT_FOUND: 5,
	ALREADY_EXISTS: 6,
	PERMISSION_DENIED: 7,
	RESOURCE_EXHAUSTED: 8,
	FAILED_PRECONDITION: 9,
	ABORTED: 10,
	OUT_OF_RANGE: 11,
	UNIMPLEMENTED: 12,
	INTERNAL: 13,
	UNAVAILABLE: 14,
	DATA_LOSS: 15,
	UNAUTHENTICATED: 16,
});

function asBytes(payload) {
	if (payload === undefined || payload === null) return EMPTY_BYTES;
	if (payload instanceof Uint8Array) return payload;
	if (payload instanceof ArrayBuffer) return new Uint8Array(payload);
	if (ArrayBuffer.isView(payload)) {
		return new Uint8Array(payload.buffer, payload.byteOffset, payload.byteLength);
	}
	throw new TypeError('three.grpc expects a Uint8Array, ArrayBuffer, or TypedArray payload');
}

function parseAddress(address, options) {
	if (typeof address !== 'string' || address.length === 0) {
		throw new TypeError('three.grpc.connect(address, options?) wants a "host:port" string');
	}
	const opts = options ?? {};
	let raw = address.trim();
	let wantTls = !!opts.tls;
	let explicitHttps = false;
	if (raw.startsWith('https://')) {
		wantTls = true;
		explicitHttps = true;
		raw = raw.slice('https://'.length);
	} else if (raw.startsWith('http://')) {
		raw = raw.slice('http://'.length);
	}
	if (wantTls && !H.grpcTlsSupported()) {
		throw new Error(
			'three.grpc.connect: TLS is not enabled in this build '
			+ '(rebuild three.c3 with -D GRPC_TLS or build-apk.sh --tls)'
		);
	}
	// Strip trailing slash if present.
	if (raw.endsWith('/')) raw = raw.slice(0, -1);

	let host = '';
	let portStr = '';
	if (raw.startsWith('[')) {
		const close = raw.indexOf(']');
		if (close < 0) {
			throw new RangeError(`three.grpc.connect: invalid IPv6 address "${address}"`);
		}
		host = raw.slice(1, close);
		if (close + 1 === raw.length && explicitHttps) {
			portStr = '443';
		} else if (raw[close + 1] === ':') {
			portStr = raw.slice(close + 2);
		} else {
			throw new RangeError(`three.grpc.connect: invalid IPv6 address "${address}"`);
		}
	} else {
		const colon = raw.lastIndexOf(':');
		if (colon > 0) {
			host = raw.slice(0, colon);
			portStr = raw.slice(colon + 1);
		} else if (colon < 0 && explicitHttps && raw.length > 0) {
			host = raw;
			portStr = '443';
		} else {
			throw new RangeError(`three.grpc.connect: expected "host:port", got "${address}"`);
		}
	}

	const port = Number(portStr);
	if (!Number.isInteger(port) || port < 1 || port > 65535) {
		throw new RangeError(`three.grpc.connect: invalid port "${portStr}" in "${address}"`);
	}
	const connectTimeoutMs = opts.connectTimeoutMs !== undefined ? Math.floor(Number(opts.connectTimeoutMs)) : 5000;
	const caPem = opts.caPem !== undefined ? opts.caPem : '';
	if (typeof caPem !== 'string') {
		throw new TypeError('three.grpc.connect: options.caPem must be a PEM string');
	}
	const serverName = opts.serverName !== undefined ? opts.serverName : '';
	if (typeof serverName !== 'string') {
		throw new TypeError('three.grpc.connect: options.serverName must be a string');
	}
	const insecureSkipVerify = !!opts.insecureSkipVerify;
	return { host, port, connectTimeoutMs, wantTls, caPem, serverName, insecureSkipVerify };
}

export class GrpcStream {
	constructor(channelId, callId, method) {
		this._channelId = channelId;
		this._callId = callId;
		this.method = method;
		this._disposed = false;
	}

	send(payload) {
		if (this._disposed) return false;
		return !!H.grpcBidiSend(this._channelId, this._callId, asBytes(payload));
	}

	halfClose() {
		if (this._disposed) return false;
		return !!H.grpcBidiHalfClose(this._channelId, this._callId);
	}

	cancel() {
		if (this._disposed) return;
		H.grpcBidiCancel(this._channelId, this._callId);
	}

	poll() {
		if (this._disposed) return [];
		const buffers = H.grpcBidiPoll(this._channelId, this._callId);
		const out = new Array(buffers.length);
		for (let i = 0; i < buffers.length; i++) {
			out[i] = new Uint8Array(buffers[i]);
		}
		return out;
	}

	_info() {
		if (this._disposed) {
			return { closed: true, status: GrpcStatus.CANCELLED, statusName: 'CANCELLED', message: 'stream disposed' };
		}
		return H.grpcBidiState(this._channelId, this._callId);
	}

	get closed() { return !!this._info().closed; }
	get status() { return this._info().status; }
	get statusName() { return this._info().statusName; }
	get message() { return this._info().message; }

	dispose() {
		if (this._disposed) return;
		this._disposed = true;
		H.grpcBidiDrop(this._channelId, this._callId);
	}
}

export class GrpcChannel {
	constructor(id, address) {
		this._id = id;
		this.address = address;
		this._closed = false;
	}

	_info() {
		if (this._closed) return { state: 'closed', error: '' };
		return H.grpcChannelInfo(this._id);
	}

	get state() { return this._info().state; }
	get lastError() { return this._info().error; }
	get closed() { return this.state === 'closed'; }

	unary(method, payload, options = {}) {
		if (typeof method !== 'string' || !method.startsWith('/')) {
			return Promise.reject(new TypeError('channel.unary(method, bytes) wants a method starting with "/"'));
		}
		const bytes = asBytes(payload);
		const timeoutMs = options && options.timeoutMs !== undefined ? Math.floor(Number(options.timeoutMs)) : 5000;
		return new Promise((resolve, reject) => {
			try {
				H.grpcUnary(
					this._id,
					method,
					bytes,
					timeoutMs,
					(res) => resolve({
						status: res.status,
						statusName: res.statusName,
						message: res.message,
						bytes: res.buffer ? new Uint8Array(res.buffer) : new Uint8Array(0),
					}),
					(err) => reject(err instanceof Error ? err : new Error(String(err))),
				);
			} catch (err) {
				reject(err);
			}
		});
	}

	bidi(method) {
		if (typeof method !== 'string' || !method.startsWith('/')) {
			throw new TypeError('channel.bidi(method) wants a method starting with "/"');
		}
		const callId = H.grpcBidiOpen(this._id, method);
		return new GrpcStream(this._id, callId, method);
	}

	close() {
		if (this._closed) return;
		this._closed = true;
		H.grpcClose(this._id);
	}
}

export const grpc = {
	tlsSupported: !!H.grpcTlsSupported(),
	Status: GrpcStatus,
	Channel: GrpcChannel,
	Stream: GrpcStream,
	connect(address, options = {}) {
		const { host, port, connectTimeoutMs, wantTls, caPem, serverName, insecureSkipVerify } = parseAddress(address, options);
		const id = H.grpcConnect(host, port, connectTimeoutMs, wantTls, caPem, serverName, insecureSkipVerify);
		return new GrpcChannel(id, `${host}:${port}`);
	},
};
