// three.c3 — Object3D and Group: the scene graph's nodes and their transforms.

import {
	Vector3, axisIndex, boxFromSix, refBounds, transformBox, asTriple,
	localMatrix3, multiplyMatrix3, applyMatrix3, invertMatrix3,
} from './math.js';

const H = globalThis.__three;

// -----------------------------------------------------------------------
// Object3D

// The Scene an object hangs under, or null for one that is not in a graph yet.
//
// By the `_isScene` marker rather than `instanceof Scene`, for the reason the
// check inside `add` uses it: the class lives in a module that extends this one.
export function sceneOf(object) {
	for (let up = object; up; up = up.parent) {
		if (up._isScene === true) return up;
	}
	return null;
}

const PLAY_OPTIONS = ['loop', 'speed', 'time', 'fade', 'sync'];
const BLEND_OPTIONS = ['fade', 'sync', 'speed'];
const ANIMATION_LOD_OPTIONS = ['interval', 'snap'];
const FOOT_IK_OPTIONS = ['pelvis', 'legs', 'reach', 'tilt', 'smooth', 'ankle', 'weight'];
const FOOT_IK_LEG_KEYS = ['upper', 'lower', 'foot'];
const CULL_VOLUME_OPTIONS = ['shape', 'center', 'radius', 'space', 'shadows', 'yMin', 'yMax'];
const CULL_SHAPES = { sphere: 1, cylinder: 2 };

// What `character.footIk()` answers with: the rig's two dials and its end. Writes
// cross to the host only when the value changes, so setting `weight` every frame
// from an eased number costs nothing on the frames it holds still.
class FootIk {
	constructor(owner, serial, weight) {
		this._owner = owner;
		this._serial = serial;
		this._weight = weight;
		this._enabled = true;
	}

	get weight() { return this._weight; }
	set weight(v) {
		const w = Math.min(1, Math.max(0, +v));
		if (!Number.isFinite(w)) throw new TypeError(`footIk: weight must be a number from 0 to 1, not ${String(v)}`);
		if (w === this._weight) return;
		this._weight = w;
		this._push();
	}

	get enabled() { return this._enabled; }
	set enabled(v) {
		if (!!v === this._enabled) return;
		this._enabled = !!v;
		this._push();
	}

	// Whether the host still has the rig: false once disposed, or once the
	// character left the scene and took its bones with it.
	get alive() { return this._serial !== 0 && this._owner._h !== null; }

	_push() {
		if (!this.alive) return;
		if (!this._owner._h.footIkSet(this._serial, this._weight, this._enabled)) this._serial = 0;
	}

	// The clip's own pose back on the bones, and the rig gone.
	dispose() {
		if (this.alive) this._owner._h.footIkDrop(this._serial);
		this._serial = 0;
	}
}

// A number a clip call can use, or a sentence naming the one that is not.
function finite(value, what, verb) {
	if (typeof value !== 'number' || !Number.isFinite(value)) {
		throw new TypeError(`${verb}(): ${what} must be a finite number, not ${String(value)}`);
	}
}

// A `sync` as the host takes it: cycles on, folded into [0, 1), or -1 for
// none. -0.25 cycles is 0.75 of one.
function cycles(sync, verb) {
	if (sync === false || sync === null || sync === undefined) return -1;
	if (sync === true) return 0;
	finite(sync, 'sync', verb);
	return sync - Math.floor(sync);
}

export class Object3D {
	constructor() {
		this._position = new Vector3(this, 0, 0, 0);
		// The rotation vector's owner is a shim rather than `this`, so that
		// writing an Euler angle both flushes and drops `_q`. See `_q`.
		this._rotation = new Vector3({ _flush: () => { this._q = null; this._flush(); } }, 0, 0, 0);
		// Whether the physics solver drives this object's transform, which
		// makes the host the authority on it rather than these numbers.
		// Set by three.physics.add for a dynamic body and by nothing else.
		this._solverOwned = false;
		// Which hand space keeps this object, such as 'three.xr.right.grip',
		// or null. Set by `three.xr.right.track`; like a solver-owned object,
		// the host moves it and reading refreshes it.
		this._trackedBy = null;
		this.scale = new Vector3(this, 1, 1, 1);
		this.children = [];
		this.parent = null;
		this._name = '';
		this._visible = true;
		// Cached subtree cull volume and opt-out flag, replayed in `_materialize`.
		this._cullVolume = null;
		this._cullExempt = false;
		this._cullDistance = 0;
		this._shadowCullDistance = 0;
		this._occluder = null;
		// Whether this object is collision geometry — see the accessor. On by
		// default, because the surprising answer is a wall walked through
		// rather than a pickup that blocks.
		this._collides = true;
		// Whether this object is collision geometry and nothing else — see the
		// accessor. Off by default; only the collision proxy an implicit shape
		// gets from `instantiate({ physics: true })` sets it.
		this._collisionOnly = false;
		this._blocks = true;
		// Which of a file's colliders this object carries, and the asset it is in;
		// -1 for none. Set by `asset.instantiate({ physics: true })`.
		this._fileBody = -1;
		this._fileAsset = null;
		// 'light' or 'camera' when this object is the file node a `{ lights: true }`
		// or `{ camera: true }` instantiation read the scene's own off. The export
		// writes those itself, so the empty is left out rather than doubled.
		this._standsIn = null;
		// Something to do the moment this object is in a scene, or null — which
		// is every object but the root of an `instantiate({ physics: true })`.
		// A body hangs on a host node and there is no host node until an `add`.
		this._onAdded = null;
		// Whether this object is in the half of the shadow map that is drawn
		// once and kept. Off by default, and the host refuses it on anything
		// with a skin, which is why the setter reads the answer back rather
		// than assuming it took.
		this._static = false;
		// An exact rotation, when this object has one — `[x, y, z, w]`. Only
		// `asset.instantiate()` sets it, because only a glTF node arrives as
		// a quaternion. `rotation` still holds the Euler equivalent and is
		// what a script reads; this is what is actually sent, because the
		// Euler form loses about 3e-4 radians at gimbal lock and a 90°
		// rotation is the most common thing anyone authors. Writing any
		// Euler component clears it — see the constructor.
		this._q = null;
		// Set only on a tree from `asset.instantiate()`: the clip names, the
		// asset they belong to, the glTF node this object came from, and
		// whether the host has been told the map yet. See `play`.
		this._clips = null;
		this._asset = null;
		this._gltfNode = -1;
		this._bound = false;
		// Which of the asset's skins poses this mesh, and whether the compute pass
		// does the posing. -1 on everything that is not a character, which is
		// almost everything. See `_materialize`.
		this._skin = -1;
		this._preskinned = false;
		// Whether this character's palette is computed from its bone nodes each
		// frame rather than keyed out of the baked table — `instantiate({ skeleton: true })`.
		// Carried on the root, because that is what `_bindAnimation` runs on.
		this._liveSkin = false;
		// The host node as its handle (a host `Node`), or null for "not in a
		// scene". The verbs about one node are methods on it.
		this._h = null;
	}

	// **Accessors rather than fields, for the solver's sake.** Everything a
	// script writes is pushed to the host and these numbers stay the truth
	// — except for a body the solver drives, where the host has moved the
	// node and nothing has told JavaScript. Reading refreshes exactly those
	// objects and costs one crossing; every other object answers from here
	// as it always did.
	get position() { this._syncSolver(); return this._position; }
	set position(v) { const [x, y, z] = asTriple(v, 'position'); this._position.set(x, y, z); }

	get rotation() { this._syncSolver(); return this._rotation; }
	set rotation(v) { const [x, y, z] = asTriple(v, 'rotation'); this._rotation.set(x, y, z); }

	_syncSolver() {
		if ((!this._solverOwned && this._trackedBy === null) || this._h === null) return;
		const { position: p, rotation: r } = H.physicsTransform(this._h);
		this._position._adopt(p[0], p[1], p[2]);
		this._rotation._adopt(r[0], r[1], r[2]);
		// The host's rotation is authoritative now, so the exact quaternion
		// a glTF node arrived with is no longer what this object is at.
		this._q = null;
	}

	get name() { return this._name; }
	set name(v) {
		this._name = String(v);
		if (this._h !== null) this._h.setName(this._name);
	}

	get visible() { return this._visible; }
	set visible(v) {
		this._visible = !!v;
		if (this._h !== null) this._h.setVisible(this._visible);
	}

	// **"This will not move again."** A static object is rasterised into the
	// shadow map once and then left there, so a village costs its shadows on
	// the frame it is built and nothing afterwards — three.stats()
	// .shadowStaticDraws is where that shows. It costs no draw call in the
	// colour pass: the flag orders copies inside their bucket rather than
	// keying one, so a static wall and a moving one over the same geometry are
	// still one draw.
	//
	// Moving it afterwards through position/rotation/scale is safe — the host
	// notices and rebuilds the map — but every such move costs the rebuild, so
	// this is for the things that genuinely stand still. Refused on a skinned
	// mesh, where a pose can change the silhouette without a transform moving,
	// and reading it back is how a script sees that.
	get static() { return this._static; }
	set static(v) {
		const want = !!v;
		this._static = this._h !== null ? !!this._h.setStatic(want) : want;
	}

	// **"This is scenery, not a wall."** Off takes the object out of the
	// spatial index entirely: nothing sweeps against it, nothing raycasts it,
	// three.query.sphere does not report it. A pickup lying on a path stops
	// being a bollard and a field of grass stops being a fence.
	//
	// `three.physics` is untouched by it — a body is a body, and a trigger
	// volume on a mesh with `collides = false` is the ordinary way to write a
	// pickup you can walk into and cannot walk into.
	//
	// NOT inherited, unlike `visible`: it says what one piece of geometry is.
	// Hiding a whole character from ONE sweep is `{ ignore }` on that call.
	// Toggling it costs an index rebuild, so it belongs where a level is
	// authored rather than in a loop — `visible` is the free one.
	get collides() { return this._collides; }
	set collides(v) {
		this._collides = !!v;
		if (this._h !== null) this._h.setCollides(this._collides);
	}

	// **"Find me, but walk past me."** Off, the object is still raycast, picked
	// and reported by `three.query.sphere`/`box`, but nothing sweeps against
	// it: not `three.query.sweep` or `overlap`, not `moveAndSlide`, not
	// `three.nav.bake` and not the sweep `three.nav.path` pulls its route tight
	// with.
	//
	// It is what a character wants. Left on, a character is a wall across
	// every route through where it stands, and its own path from where it
	// stands comes back empty, because its first step starts inside itself.
	// `collides = false` fixed that by taking it out of the picks too.
	//
	// NOT inherited, for `collides`' reason — set it on the meshes, which is
	// what `traverse` is for. Free to toggle: unlike `collides`, nothing is
	// rebuilt.
	get blocks() { return this._blocks; }
	set blocks(v) {
		this._blocks = !!v;
		if (this._h !== null) this._h.setBlocks(this._blocks);
	}

	// **"This is a shape, not a picture."** On, the object is swept against,
	// raycast and reported by every query, and drawn by nothing — no draw call,
	// no instance, no triangles in `three.stats()`.
	//
	// It is what a `KHR_implicit_shapes` box or capsule becomes:
	// `instantiate({ physics: true })` gives the shape a low-poly proxy mesh and
	// sets this, so a barrel collides as a box and a soldier as a capsule while
	// the art draws as itself. Hiding the proxy with `visible = false` would not
	// do — an invisible node is skipped when a query is *answered*, which is
	// right for a hidden character and wrong for a collider.
	//
	// Setting it by hand is the other half of `collides = false`: the two
	// together are how a script writes an invisible wall over a mesh it also
	// wants to see.
	get collisionOnly() { return this._collisionOnly; }
	set collisionOnly(v) {
		this._collisionOnly = !!v;
		if (this._h !== null) this._h.setCollisionOnly(this._collisionOnly);
	}

	// Opt this object and its descendants out of any ancestor's cull volume.
	get cullExempt() { return this._cullExempt; }
	set cullExempt(v) {
		this._cullExempt = !!v;
		if (this._h !== null) this._h.setCullExempt(this._cullExempt);
	}

	// Maximum camera distance in metres before this object is camera-culled (0 = unlimited).
	get cullDistance() { return this._cullDistance; }
	set cullDistance(v) {
		const d = +v;
		if (!Number.isFinite(d) || d < 0) {
			throw new RangeError(`cullDistance must be a non-negative finite number, got ${v}`);
		}
		this._cullDistance = d;
		if (this._h !== null) this._h.setCullDistance(d);
	}

	// Maximum camera distance in metres for retaining off-camera shadow casters (0 = unlimited).
	get shadowCullDistance() { return this._shadowCullDistance; }
	set shadowCullDistance(v) {
		const d = +v;
		if (!Number.isFinite(d) || d < 0) {
			throw new RangeError(`shadowCullDistance must be a non-negative finite number, got ${v}`);
		}
		this._shadowCullDistance = d;
		if (this._h !== null) this._h.setShadowCullDistance(d);
	}

	// Clip this object's subtree to a world- or local-space sphere or cylinder.
	// Siblings outside this subtree (such as VR hands or menus) are untouched.
	setCullVolume(options) {
		if (options === null || typeof options !== 'object' || Array.isArray(options)) {
			throw new TypeError(
				'setCullVolume(options) wants { shape, center, radius, space, shadows, yMin, yMax } — '
				+ 'call clearCullVolume() to remove it'
			);
		}
		for (const key of Object.keys(options)) {
			if (!CULL_VOLUME_OPTIONS.includes(key)) {
				throw new TypeError(
					`setCullVolume(): '${key}' is not an option — takes: ${CULL_VOLUME_OPTIONS.join(', ')}`
				);
			}
		}
		const shapeName = options.shape ?? 'sphere';
		const shape = CULL_SHAPES[shapeName];
		if (!shape) {
			throw new TypeError(
				`setCullVolume(): shape must be 'cylinder' or 'sphere', got ${JSON.stringify(options.shape)}`
			);
		}
		let center;
		if (options.center === undefined || options.center === null) {
			center = [0, 0, 0];
		} else if (Array.isArray(options.center)) {
			if (options.center.length === 2) {
				center = [+options.center[0], 0, +options.center[1]];
			} else if (options.center.length === 3) {
				center = [+options.center[0], +options.center[1], +options.center[2]];
			} else {
				throw new TypeError('setCullVolume(): center wants [x, y, z], [x, z], or a Vector3');
			}
		} else if (typeof options.center === 'object' && 'x' in options.center) {
			center = [
				+options.center.x,
				options.center.y === undefined ? 0 : +options.center.y,
				options.center.z === undefined ? 0 : +options.center.z,
			];
		} else {
			throw new TypeError('setCullVolume(): center wants [x, y, z], [x, z], or a Vector3');
		}
		if (!center.every(Number.isFinite)) {
			throw new TypeError('setCullVolume(): center components must be finite numbers');
		}
		const radius = +options.radius;
		if (!Number.isFinite(radius) || radius < 0) {
			throw new RangeError(`setCullVolume(): radius must be a non-negative finite number, got ${options.radius}`);
		}
		const space = options.space ?? 'world';
		if (space !== 'world' && space !== 'local') {
			throw new TypeError(`setCullVolume(): space must be 'world' or 'local', got ${JSON.stringify(space)}`);
		}
		if (options.shadows !== undefined && typeof options.shadows !== 'boolean') {
			throw new TypeError('setCullVolume(): shadows must be true or false');
		}
		const cullShadows = options.shadows ?? true;
		const yMin = options.yMin === undefined || options.yMin === null ? -1e30 : +options.yMin;
		const yMax = options.yMax === undefined || options.yMax === null ? 1e30 : +options.yMax;
		if (!Number.isFinite(yMin) || !Number.isFinite(yMax)) {
			throw new TypeError('setCullVolume(): yMin and yMax must be finite numbers');
		}
		this._cullVolume = {
			shape,
			center,
			radius,
			localSpace: space === 'local',
			cullShadows,
			yMin,
			yMax,
		};
		if (this._h !== null) {
			this._h.setCullVolume(
				shape, center[0], center[1], center[2], radius, space === 'local', cullShadows, yMin, yMax
			);
		}
		return this;
	}

	// Remove any spatial cull volume anchored on this object.
	clearCullVolume() {
		this._cullVolume = null;
		if (this._h !== null) this._h.clearCullVolume();
		return this;
	}

	// Whether this object contributes a solid occluder to software occlusion culling.
	get occluder() { return this._occluder !== null; }
	set occluder(v) {
		if (!v) this.clearOccluder();
		else this.setOccluder(v);
	}

	// Mark this object as a conservative software occluder (box or low-poly mesh).
	// Accepts `true`, `{ mode: 'box', inset }`, `{ mode: 'mesh' }`, `{ min, max, inset }`,
	// or `{ center, size, inset }`. Pass `false`/`null` or call `clearOccluder()` to remove.
	setOccluder(options = true) {
		if (options === false || options === null) return this.clearOccluder();
		if (options === true) {
			this._occluder = { kind: 'box', min: [0, 0, 0], max: [0, 0, 0], custom: false, inset: 0 };
		} else if (typeof options === 'object' && !Array.isArray(options)) {
			const ALLOWED = ['mode', 'min', 'max', 'center', 'size', 'inset'];
			for (const key of Object.keys(options)) {
				if (!ALLOWED.includes(key)) {
					throw new TypeError(`setOccluder(): unknown option '${key}' — takes: ${ALLOWED.join(', ')}`);
				}
			}
			const mode = options.mode ?? 'box';
			if (mode === 'mesh') {
				this._occluder = { kind: 'mesh' };
			} else if (mode === 'box') {
				const inset = options.inset === undefined ? 0 : +options.inset;
				if (!Number.isFinite(inset) || inset < 0) {
					throw new RangeError(`setOccluder(): inset must be a non-negative finite number, got ${options.inset}`);
				}
				if (options.min !== undefined || options.max !== undefined) {
					const minP = asTriple(options.min, 'setOccluder() min');
					const maxP = asTriple(options.max, 'setOccluder() max');
					if (!(minP[0] < maxP[0] && minP[1] < maxP[1] && minP[2] < maxP[2])) {
						throw new RangeError('setOccluder(): min must be strictly less than max on all axes');
					}
					this._occluder = { kind: 'box', min: minP, max: maxP, custom: true, inset };
				} else if (options.size !== undefined) {
					const sz = asTriple(options.size, 'setOccluder() size');
					if (!(sz[0] > 0 && sz[1] > 0 && sz[2] > 0)) {
						throw new RangeError('setOccluder(): size components must be positive finite numbers');
					}
					const c = options.center !== undefined ? asTriple(options.center, 'setOccluder() center') : [0, 0, 0];
					const minP = [c[0] - sz[0] * 0.5, c[1] - sz[1] * 0.5, c[2] - sz[2] * 0.5];
					const maxP = [c[0] + sz[0] * 0.5, c[1] + sz[1] * 0.5, c[2] + sz[2] * 0.5];
					this._occluder = { kind: 'box', min: minP, max: maxP, custom: true, inset };
				} else {
					this._occluder = { kind: 'box', min: [0, 0, 0], max: [0, 0, 0], custom: false, inset };
				}
			} else {
				throw new TypeError(`setOccluder(): mode must be 'box' or 'mesh', got ${JSON.stringify(mode)}`);
			}
		} else {
			throw new TypeError('setOccluder() wants true, false, or an options object');
		}
		if (this._h !== null) this._pushOccluder(this._h);
		return this;
	}

	clearOccluder() {
		this._occluder = null;
		if (this._h !== null) this._h.clearOccluder();
		return this;
	}

	_pushOccluder(h) {
		const o = this._occluder;
		if (o === null) return;
		if (o.kind === 'mesh') h.setOccluderMesh();
		else h.setOccluderBox(o.min[0], o.min[1], o.min[2], o.max[0], o.max[1], o.max[2], o.custom, o.inset);
	}

	// What this object draws, or null for a group. Overridden by Mesh.
	_ref() { return null; }

	// Which of the host's materials this object draws with, or -1 for "say
	// nothing and leave it at the default". A Mesh answers with the
	// ShaderMaterial it was given; a helper answers with the line material,
	// which is the one thing here a script cannot name. A Group has no
	// `_material` at all, so it answers -1 and costs no crossing.
	_hostMaterial() { return this._material ? this._material._index() : -1; }

	// -------------------------------------------------------------------
	// Animation
	//
	// Only an object from `asset.instantiate()` has any: a clip targets
	// glTF nodes, so playing one needs a subtree that came from a file. On
	// anything else `animations` is empty and `play` throws with a sentence
	// saying which door to use, rather than returning false and leaving a
	// script to wonder whether the clip name was wrong.
	//
	// **A stack of up to four clips, not an AnimationMixer.** `play` raises
	// one clip to the whole of the picture over `fade` seconds and lowers
	// the rest; `blend` holds several at the weights asked for — a walk and a
	// run mixed by speed. There are no action objects to keep: the stack is
	// the character's, and `animation.layers` reads it back.

	get animations() { return this._clips ? this._clips.slice() : []; }

	// Where the clip that is most of the picture is: `{ name, time, duration,
	// speed, loop, playing, weight, layers }`, `layers` the same shape for
	// every clip on the stack — or null before anything has played. A fresh
	// object per read, so holding one is holding a snapshot.
	get animation() {
		if (this._h === null || !this._clips) return null;
		return this._h.animationState();
	}

	// `fade` crossfades out of whatever is posing the character, in seconds —
	// a held pose included. **Asking to fade into the clip that is already
	// playing does not restart it** but takes its `speed` and `loop`, which
	// is what makes `play(state.clip, { fade: 0.2, speed })` safe to call from
	// a state machine that runs every frame. Restarting a clip outright is
	// `play` without a fade. `sync` starts the new clip at the old one's
	// phase, `true` for the same phase or a number of cycles to add to it.
	play(name, options = {}) {
		this._checkAnimationOptions(options, PLAY_OPTIONS, `play("${name}")`);
		const { loop = true, speed = 1, time = 0, fade = 0, sync = false } = options;
		this._requireClips(`play("${name}")`);
		this._requireClip(name);
		finite(speed, 'speed', 'play'); finite(time, 'time', 'play'); finite(fade, 'fade', 'play');
		// The host learns the node map on the first play and not before: a
		// prop that never animates never sends it.
		this._bindAnimation();
		const played = this._h.playAnimation(String(name), !!loop, +speed, +time, +fade,
			cycles(sync, 'play'));
		if (!played) this._gone(`play("${name}")`);
		return this;
	}

	// Several clips at once: `{ walk: 0.7, run: 0.3 }`. Each named clip's
	// weight moves to the number given over `fade` seconds and every other
	// clip leaves; a clip already playing is never restarted, so this is
	// safe to call every frame with weights that drift a little each time.
	// Weights summing past one are normalised; to less, the rest pose shows
	// through the remainder.
	//
	// `sync` locks the named clips to one shared cycle so loops of different
	// lengths keep their feet together: `true` for every clip on the same
	// phase, or `{ run: 0.5 }` for a clip that starts half a cycle on — the
	// walk on its left foot and the run on its right.
	blend(weights, options = {}) {
		this._checkAnimationOptions(options, BLEND_OPTIONS, 'blend()');
		const { fade = 0, sync = false, speed = 1 } = options;
		this._requireClips('blend()');
		if (weights === null || typeof weights !== 'object' || Array.isArray(weights)) {
			throw new TypeError('blend(weights) wants { clip: weight, ... }, e.g. { walk: 0.7, run: 0.3 }');
		}
		const names = Object.keys(weights);
		if (names.length === 0 || names.length > 4) {
			throw new TypeError(`blend() holds one to four clips at once, not ${names.length}`);
		}
		finite(fade, 'fade', 'blend'); finite(speed, 'speed', 'blend');
		if (sync !== false && sync !== true && (sync === null || typeof sync !== 'object')) {
			throw new TypeError('blend(): sync is true, false, or { clip: cyclesOn, ... }');
		}
		const args = [];
		for (const name of names) {
			this._requireClip(name);
			const weight = weights[name];
			finite(weight, `weight of "${name}"`, 'blend');
			let offset = -1;
			if (sync === true) offset = 0;
			else if (sync && typeof sync === 'object') {
				if (name in sync) offset = cycles(sync[name], 'blend');
			}
			args.push(name, +weight, offset);
		}
		if (sync && typeof sync === 'object') {
			for (const key of Object.keys(sync)) {
				if (!names.includes(key)) {
					throw new TypeError(`blend(): sync names "${key}", which is not one of the clips being blended (${names.join(', ')})`);
				}
			}
		}
		this._bindAnimation();
		if (!this._h.blendAnimation(+fade, +speed, ...args)) this._gone('blend()');
		return this;
	}

	// Holds every clip where it is. Not in a scene yet is nothing playing,
	// which is not an error; no clips at all is the wrong object.
	stop() {
		if (!this._clips) this._requireClips('stop()');
		if (this._h !== null) this._h.stopAnimation();
		return this;
	}

	// Throttles animation updates (`interval` seconds between pose updates, 0 for
	// every frame) and optionally snaps baked playback to the nearest frame
	// (`snap: true`, setting `pose_t = 0` to halve GPU joint reads).
	setAnimationLod(options = {}) {
		this._checkAnimationOptions(options, ANIMATION_LOD_OPTIONS, 'setAnimationLod()');
		const { interval = 0, snap = false } = options || {};
		this._requireClips('setAnimationLod()');
		finite(interval, 'interval', 'setAnimationLod');
		if (interval < 0) {
			throw new RangeError(`setAnimationLod(): interval must be >= 0, not ${interval}`);
		}
		this._bindAnimation();
		if (!this._h.setAnimationLod(+interval, !!snap)) this._gone('setAnimationLod()');
		return this;
	}

	_checkAnimationOptions(options, keys, where) {
		if (options === null || options === undefined) return;
		if (typeof options !== 'object') {
			throw new TypeError(`${where} wants an options object, not ${JSON.stringify(options)}`);
		}
		for (const key of Object.keys(options)) {
			if (!keys.includes(key)) {
				throw new TypeError(`${where}: '${key}' is not an option — this call takes: ${keys.join(', ')}`);
			}
		}
	}

	_requireClips(where) {
		if (!this._clips) {
			throw new Error(
				`${where} works on an object from asset.instantiate(), which is what carries a file's `
				+ 'animation clips. This object has none.'
			);
		}
		if (this._h === null) {
			throw new Error(`${where} needs ${this._name || 'the object'} to be in a scene — add it first`);
		}
	}

	_requireClip(name) {
		if (!this._clips.includes(name)) {
			const have = this._clips.length ? this._clips.join(', ') : '(none)';
			throw new Error(`no animation named "${name}" — this one has: ${have}`);
		}
	}

	// The clip was found and the object is in a scene, so the host saying no
	// means the one thing left: the file it came from is gone.
	_gone(where) {
		this._bound = false;
		throw new Error(`${where}: the asset ${this._name || 'this object'} came from has been unloaded, so it has no clips to play`);
	}

	// -------------------------------------------------------------------
	// Sockets
	//
	// "Put the sword in the character's hand." The bone is named by the
	// file — `asset.bones` is the list — and what comes back is an ordinary
	// object to `add` things to.
	//
	// **The two kinds of character answer this differently and on purpose.**
	// With `skeleton: true` the bones already are objects in the tree, so
	// this hands back the bone itself: moving it moves the skin, and what is
	// parented to it rides along through the ordinary graph. A baked
	// character has no bone objects at all — dropping them is what makes a
	// hundred of them a hundred nodes — so this makes one and the host keeps
	// it on the bone, reading the transform out of the pose table the
	// character is already being drawn from. Either way the answer is
	// something you can `add` to.
	//
	// Called twice for one bone on a baked character, it builds two holders.
	// That is deliberate: they are ordinary objects with their own children,
	// and deduping them would make removing one remove the other's contents.
	socket(name) {
		if (this._h === null) {
			throw new Error(`socket("${name}") needs ${this._name || 'the object'} to be in a scene — add it first`);
		}
		if (this._liveSkin) {
			const bone = this.getObjectByName(String(name));
			if (!bone) throw new Error(`no bone named "${name}" — ${this._boneList()}`);
			return bone;
		}
		// On the skinned mesh that carries the bone, because the pose is in that
		// mesh's space. In a whole file that is the root's own, and in
		// `asset.node()` of a character placed in a level it is not.
		const meshes = [];
		this.traverse((o) => { if (o._skin >= 0) meshes.push(o); });
		const holder = new Object3D();
		holder.name = String(name);
		for (const mesh of meshes.length ? meshes : [this]) {
			mesh.add(holder);
			if (holder._h.bindSocket(mesh._h, String(name))) return holder;
			mesh.remove(holder);
		}
		throw new Error(`no bone named "${name}" — ${this._boneList()}`);
	}

	// Pose every skinned mesh under this object from another character's rig and
	// animations — for modular clothing in separate .glb files that carry weights
	// against the same bone names without duplicating clips. Pass null to detach
	// and restore the rest pose.
	followRig(target) {
		if (this._h === null) {
			throw new Error(`followRig() needs ${this._name || 'the object'} to be in a scene — add it first`);
		}
		const meshes = [];
		this.traverse((o) => { if (o._skin >= 0 && o._h !== null) meshes.push(o); });
		if (target === null || target === undefined) {
			for (const mesh of meshes) mesh._h.unfollowRig();
			return this;
		}
		if (!(target instanceof Object3D)) {
			throw new Error('followRig() expects an Object3D character or null');
		}
		if (target._h === null) {
			throw new Error(`followRig() needs ${target._name || 'the target'} to be in a scene — add it first`);
		}
		if (!meshes.length) {
			throw new Error(`followRig() needs at least one skinned mesh under ${this._name || 'this object'}`);
		}
		for (const mesh of meshes) {
			if (!mesh._h.followRig(target._h)) {
				throw new Error(
					`followRig() could not match bones on "${mesh._name || 'mesh'}" to "${target._name || 'target'}" — ${target._boneList()}`
				);
			}
		}
		return this;
	}

	// What the rig does have, for the sentence above. `_bones` is set by
	// `asset.instantiate()`; anything else is not a character and says so.
	_boneList() {
		if (!this._bones) {
			return 'socket() works on a character from asset.instantiate(). This object has no skeleton.';
		}
		return this._bones.length ? `this one has: ${this._bones.join(', ')}` : 'this one has no bones';
	}

	// -------------------------------------------------------------------
	// Feet on the ground
	//
	// The clip was authored on a flat floor; this bends the legs so the feet
	// meet the ground under them, every frame, after everything that moves the
	// character. A ray under each foot, the pelvis lowered for the lower one, a
	// two-bone solve per leg and the foot turned to the slope while it stands.
	// It writes bones, so it needs them: `{ skeleton: true }`.
	footIk(options = {}) {
		const where = 'footIk()';
		this._checkAnimationOptions(options, FOOT_IK_OPTIONS, where);
		if (this._h === null) {
			throw new Error(`${where} needs ${this._name || 'the object'} to be in a scene — add it first`);
		}
		if (!this._clips) {
			throw new Error(`${where} works on the object asset.instantiate() or asset.node() returned — the character's root. This object is not one.`);
		}
		if (!this._liveSkin) {
			const name = this._name || 'name';
			throw new Error(
				`${where} moves bones, and ${this._name || 'this character'} was loaded without them — `
				+ `asset.node('${name}', { skeleton: true }) or asset.instantiate(name, { skeleton: true }) keeps them`
			);
		}
		const { pelvis, legs, reach = 0.35, tilt = 30, smooth = 0.08, ankle = 0, weight = 1 } = options;
		finite(reach, 'reach', 'footIk'); finite(tilt, 'tilt', 'footIk');
		finite(smooth, 'smooth', 'footIk'); finite(ankle, 'ankle', 'footIk'); finite(weight, 'weight', 'footIk');
		if (!Array.isArray(legs) || legs.length < 1 || legs.length > 4) {
			throw new TypeError(`${where}: legs is one to four { upper, lower, foot } bone names, e.g. [{ upper: 'thigh_L', lower: 'knee_L', foot: 'ankle_L' }, ...]`);
		}
		const bone = (name) => {
			const found = typeof name === 'string' ? this.getObjectByName(name) : null;
			if (!found || found === this) throw new Error(`no bone named "${name}" — ${this._boneList()}`);
			return found;
		};
		const chain = [bone(pelvis)];
		for (const leg of legs) {
			if (leg === null || typeof leg !== 'object') throw new TypeError(`${where}: each leg is { upper, lower, foot }`);
			for (const key of Object.keys(leg)) {
				if (!FOOT_IK_LEG_KEYS.includes(key)) throw new TypeError(`${where}: '${key}' is not part of a leg — a leg is { upper, lower, foot }`);
			}
			const [upper, lower, foot] = FOOT_IK_LEG_KEYS.map((k) => bone(leg[k]));
			if (lower.parent !== upper) throw new Error(`${where}: "${leg.lower}" does not hang from "${leg.upper}" — a leg is three bones, each the parent of the next`);
			if (foot.parent !== lower) throw new Error(`${where}: "${leg.foot}" does not hang from "${leg.lower}" — a leg is three bones, each the parent of the next`);
			let above = upper.parent;
			while (above && above !== chain[0]) above = above.parent;
			if (!above) throw new Error(`${where}: "${leg.upper}" is not under the pelvis "${pelvis}"`);
			chain.push(upper, lower, foot);
		}
		// Bound now if nothing has played yet: the rig needs the host's player.
		this._bindAnimation();
		const pairs = new Int32Array(chain.length * 2);
		chain.forEach((o, i) => { pairs[i * 2] = o._h.index; pairs[i * 2 + 1] = o._h.generation; });
		const w = Math.min(1, Math.max(0, weight));
		const serial = this._h.footIk(pairs, reach, tilt, smooth, ankle, w);
		if (!serial) throw new Error(`${where}: the host refused the rig on ${this._name || 'this character'} — it is not a live skeleton`);
		return new FootIk(this, serial, w);
	}

	// Flat triples — glTF node index, host node index, host node generation
	// — for every descendant that came from a glTF node, read off its handle. The per-primitive
	// children `instantiate()` synthesizes carry no glTF index and are
	// skipped, because no channel can name them.
	_bindAnimation() {
		if (this._bound) return;
		const pairs = [];
		const walk = (o) => {
			if (o._gltfNode >= 0 && o._h !== null) pairs.push(o._gltfNode, o._h.index, o._h.generation);
			for (const c of o.children) walk(c);
		};
		walk(this);
		// Cached only when the host took it: a bind it refused — the asset gone,
		// or a file with neither clips nor a skin — is asked again next time
		// rather than remembered as done.
		this._bound = this._h.bindAnimation(this._asset, pairs, !!this._liveSkin) === true;
	}

	_flush() {
		const h = this._h;
		if (h === null) return;
		if (this._trackedBy !== null) {
			throw new Error(`this object is kept on ${this._trackedBy} — untrack it first, or move a child of it`);
		}
		const { position: p, rotation: r, scale: s } = this;
		h.setTransform(p._x, p._y, p._z, r._x, r._y, r._z, s._x, s._y, s._z);
		if (this._q) h.setQuaternion(this._q[0], this._q[1], this._q[2], this._q[3]);
	}

	// Create the host node for this object under `parent`, then replay
	// everything set before the add, then do the same for the subtree.
	_materialize(parent) {
		const ref = this._ref();
		// A null asset is a group.
		const h = H.add(ref ? ref._asset : null, ref ? ref.mesh : -1, parent._h, this._name);
		// The host's Node: one object per live node, so a hit or an event names
		// it back and `owner` is the object the script built.
		this._h = h;
		h.owner = this;
		this._flush();
		if (!this._visible) h.setVisible(false);
		if (this._cullExempt) h.setCullExempt(true);
		if (this._cullDistance > 0) h.setCullDistance(this._cullDistance);
		if (this._shadowCullDistance > 0) h.setShadowCullDistance(this._shadowCullDistance);
		if (this._occluder !== null) this._pushOccluder(h);
		if (this._cullVolume !== null) {
			const v = this._cullVolume;
			h.setCullVolume(
				v.shape, v.center[0], v.center[1], v.center[2], v.radius, v.localSpace, v.cullShadows, v.yMin, v.yMax
			);
		}
		if (!this._collides) h.setCollides(false);
		if (this._collisionOnly) h.setCollisionOnly(true);
		if (!this._blocks) h.setBlocks(false);
		if (this._fileBody >= 0) h.setFileBody(this._fileAsset, this._fileBody);

		const material = this._hostMaterial();
		if (material >= 0) H.setMaterial(h, material);
		// Only when they are not the identity: `_materialize` runs once per
		// object added, and a scene of ten thousand default-coloured meshes
		// should not pay twenty thousand crossings to say "white, row zero".
		if (this._color && !(this._color[0] === 1 && this._color[1] === 1 && this._color[2] === 1 && this._color[3] === 1)) {
			h.setColor(...this._color);
		}
		if (this._variant) h.setVariant(this._variant);
		// Replayed like colour and variant, and only when something is actually
		// worn: an all-zero vector is the neutral mesh, which is what the host
		// already has, so sending it would be a crossing to say nothing.
		if (this._weights && this._weights.toArray().some(w => w !== 0)) this._weights._push();
		// A skinned mesh learns its skeleton here and nowhere else: this is the
		// first moment there is a host node to tell, and the host's own
		// `instantiate` — which sets it as it builds — is not the path a script
		// takes. Without it a character from `asset.instantiate()` would draw its
		// bind pose forever.
		if (this._skin >= 0) h.bindSkin(this._skin, !!this._preskinned);
		// **After `bindSkin`, not before.** The host refuses a static caster that
		// has a skin, and it learns about the skin on the line above — so asking
		// first would be told yes and then quietly overruled, and `this._static`
		// would disagree with the node for the rest of the session.
		if (this._static) this._static = !!h.setStatic(true);

		for (const child of this.children) child._materialize(this);
		// **A live character needs its player before anything plays**, unlike every
		// other use of the map: the palette is computed from the bone nodes each
		// frame, and the player is what holds the map from the file's joints to
		// this copy's nodes. A script that only wants to aim a head never calls
		// `play`, and without this its bones would move nothing.
		//
		// After the children, because the map is of the whole subtree and they have
		// only just been given host nodes.
		if (this._liveSkin && this._asset) this._bindAnimation();
		// Last, because it is the only thing here that may look at the finished
		// subtree — the file's bodies do. Cleared before it runs, so an object
		// added, removed and added again does it once.
		if (this._onAdded) {
			const run = this._onAdded;
			this._onAdded = null;
			run(this);
		}
	}

	// The host node is gone; this object is a detached description again, and
	// re-adding it builds a new node. The whole subtree goes with it, because
	// removing a node removes its descendants.
	_demote() {
		this._h = null;
		// The host forgets a dead node's tracking, so this object does too.
		this._trackedBy = null;
		// The host dropped the player along with the nodes, so the map has to be
		// sent again if this subtree is re-added. Without this a character removed
		// and put back would keep its clips and quietly stop being posed by them.
		this._bound = false;
		for (const child of this.children) child._demote();
	}

	// Adding something that already has a parent moves it, which is what
	// Three.js does — and moving keeps the node rather than destroying and
	// rebuilding it, so a handle to a re-parented object stays valid and the
	// generation does not climb. Three cases: both in the scene is a
	// re-parent, neither is bookkeeping, and moving a live object under a
	// detached one takes it out of the scene.
	add(...objects) {
		for (const o of objects) {
			if (o === this) throw new TypeError('an object cannot be added to itself');
			if (!(o instanceof Object3D)) throw new TypeError('add() wants a Mesh, a Group or a Scene');
			// By marker rather than `instanceof Scene`: the class lives in a module
			// that extends this one, and a base importing its subclass is the one
			// import cycle module evaluation cannot untangle.
			if (o != null && o._isScene === true) throw new TypeError('a Scene cannot be added to anything');
			// A cycle would make the world-matrix walk recur forever.
			for (let up = this; up; up = up.parent) {
				if (up === o) throw new TypeError(`that would make ${o._name || 'an object'} its own ancestor`);
			}
			// Two scenes are two node pools, so moving between them would mean
			// destroying the subtree and rebuilding it under the other root — which
			// is exactly what re-parenting is documented NOT to do, because a
			// rebuild invalidates every handle into something that never left the
			// graph. The host refuses this too, and that refusal is the backstop
			// rather than the check: it arrives after the lines below have already
			// moved the object in the JavaScript tree.
			const from = sceneOf(o);
			const to = sceneOf(this);
			if (from !== null && to !== null && from !== to) {
				throw new TypeError('an object cannot be moved between scenes — rebuild it in the one you want it in');
			}

			if (o.parent) {
				const at = o.parent.children.indexOf(o);
				if (at >= 0) o.parent.children.splice(at, 1);
			}
			o.parent = this;
			this.children.push(o);

			if (this._h !== null) {
				if (o._h !== null) {
					// Tracking is top-level only, so a move under a parent ends it.
					if (o._trackedBy !== null) {
						o._h.xrUntrack();
						o._trackedBy = null;
					}
					o._h.setParent(this._h);
				} else {
					o._materialize(this);
				}
			} else if (o._h !== null) {
				o._h.remove();
				o._demote();
			}
		}
		return this;
	}

	remove(...objects) {
		for (const o of objects) {
			const at = this.children.indexOf(o);
			if (at < 0) continue;
			this.children.splice(at, 1);
			o.parent = null;
			if (o._h !== null) {
				o._h.remove();
				o._demote();
			}
		}
		return this;
	}

	// Depth first, this object included — Three.js's order. The child list is
	// copied so a callback that removes things does not skip siblings.
	traverse(fn) {
		fn(this);
		for (const child of [...this.children]) child.traverse(fn);
	}

	getObjectByName(name) {
		let found = null;
		this.traverse(o => { if (found === null && o.name === name) found = o; });
		return found;
	}

	getWorldPosition() {
		if (this._h === null) throw new Error('this object is not in a scene yet — add() it first');
		const [x, y, z] = this._h.worldPosition();
		return new Vector3(null, x, y, z);
	}

	// -------------------------------------------------------------------
	// Measuring, and placing against what was measured
	//
	// Two boxes, and the split between them is the whole design:
	//
	//   boundingBox()      world space, computed by the host, for asking
	//                      where something *ended up*.
	//   boundsInParent()   the parent's space, computed here, for deciding
	//                      where something *should go*.
	//
	// Placement is the second one because that is the frame a script writes
	// in. A window is positioned inside its building's group; the group is
	// then rotated to face the square. Aligning in world space would mean
	// undoing that rotation to write a local `position`, and the round trip
	// through a matrix inverse is both slower and a place to be subtly wrong
	// at 90°, which is the single most common angle anyone types.

	// The world-space box of this object and everything under it, or null
	// when nothing in the subtree draws. Throws if this is not in a scene:
	// world space is a thing a scene has, and answering with the local box
	// would be a wrong answer rather than a missing one.
	boundingBox() {
		if (this._h === null) throw new Error('this object is not in a scene yet — add() it first');
		return boxFromSix(this._h.objectBounds());
	}

	// This object's box in its parent's coordinates — its own mesh, its
	// descendants, and its own local transform applied. Works before `add()`,
	// which is the point: a kit piece can be sized and placed while it is
	// still a detached description.
	boundsInParent() {
		const ref = this._ref();
		let box = ref === null ? null : refBounds(ref, 'boundsInParent()');
		for (const child of this.children) {
			const inner = child.boundsInParent();
			if (inner === null) continue;
			box = box === null ? inner : box.union(inner);
		}
		if (box === null) return null;
		return transformBox(box, this.position, this.rotation, this.scale);
	}

	// Move along one axis until a chosen face of this object's box sits at
	// `at`, in the parent's coordinates. The verb that replaces arithmetic
	// on a hand-copied size table.
	//
	//   piece.align('y', 'min', 0)          // stand it on the ground
	//   piece.align('z', 'min', wallZ)      // back face flush with the wall
	//
	// Only `position` moves; rotation and scale are inputs to where the box
	// is, so set them first.
	align(axis, edge, at) {
		const box = this.boundsInParent();
		if (box === null) throw new Error(noBox('align()'));
		const key = ['x', 'y', 'z'][axisIndex(axis, 'align()')];
		const to = +at;
		if (!Number.isFinite(to)) throw new TypeError(`align(${axis}, ${edge}, at) wants a number for at`);
		this.position[key] += to - box.edge(axis, edge);
		return this;
	}

	// **Put this piece on one side of another one, touching.** The verb a kit
	// is built with: a wing on the front of a hall, a course on the wall under
	// it, a storey on a storey.
	//
	//   wing.snapTo(hall, '+z');                            // on the hall's +z side
	//   lean.snapTo(hall, '+z', { x: 'center', y: 'min' });
	//
	// `side` is one of `'+x' '-x' '+y' '-y' '+z' '-z'` and says which side of
	// `other` this piece goes on. `'+z'` puts my min face on your max face,
	// `'-z'` my max face on your min face, and x and y the same way. **One
	// direction names both faces**, which is the whole reason for the verb:
	// "my min meets your max on z" is a sentence a reader has to solve, and
	// "on your +z side" is one they can see. Anything else is refused with the
	// six listed, because a guessed side is a piece inside a wall.
	//
	// **An axis nobody names does not move.** A piece straight off the loader
	// stands at the origin, so `wing.snapTo(hall, '+z')` alone lands it at
	// x = 0 — say what the other two axes do:
	//
	//   'min' | 'center' | 'max'    one word, the same face on both boxes
	//   { mine, theirs, offset }    the long form, for the placement a word
	//                               will not say — a post centred on a corner
	//                               is `{ x: { mine: 'center', theirs: 'max' } }`
	//
	// The side's own axis is not among them: the side already said what that
	// axis does, so naming it is a contradiction and is refused rather than
	// silently won by one of the two.
	//
	// `gap` is a distance along the side, with `row`'s sign convention — a
	// positive one leaves a gap, a negative one laps the pieces over each
	// other, which is what a course of roof tiles is:
	//
	//   tiles.snapTo(lower, '+y', { gap: -0.05 });
	//
	// **Or the name of a marker both pieces carry**, for the mating surface
	// that is not one of the six faces — two roof slopes meeting along a
	// pitch, where the boxes overlap by the slab's thickness and there is no
	// face on either piece for the other to touch:
	//
	//   slope.snapTo(other, 'ridge');
	//
	// A marker is a named empty — the leaf node a `.glb` carries with no mesh,
	// the same way a Blender kit ships a connection point, and equally an
	// `Object3D` a script added by hand. `getObjectByName` finds it on each
	// piece and the two markers' world positions are made to coincide.
	// **This never rotates**: set `rotation` first, exactly as for a box
	// snap. Since the marker decides all three axes, `axes` and `gap` are
	// refused rather than silently ignored — an offset afterwards is
	// `position.x += ...`, which a script can already do.
	snapTo(other, side, axes = {}) {
		if (!(other instanceof Object3D)) {
			throw new TypeError('snapTo(other) wants another object as its first argument');
		}
		if (typeof side !== 'string') {
			throw new TypeError(
				'snapTo(other, side) wants the side of the other object to go on — one of '
				+ `${SIDES.map(s => `'${s}'`).join(', ')} — or the name of a marker both pieces `
				+ `carry — not ${JSON.stringify(side)}`);
		}
		if (!SIDES.includes(side)) return this._snapToMarker(other, side, axes);
		if (axes === null || typeof axes !== 'object') {
			throw new TypeError('snapTo(other, side, axes) wants an object of axes as its third argument');
		}
		const axis = side[1];
		if (axis in axes) {
			throw new TypeError(
				`snapTo(other, '${side}', axes): '${side}' already says what ${axis} does, so ${axis} `
				+ 'is not one of the axes to name — the other two are. For a different face on this '
				+ 'axis, snap to the side that is that face, or use alignTo.');
		}
		const specs = alignSpecs(axes, 'snapTo()', SNAP_KEYS);
		const gap = axes.gap === undefined ? 0 : +axes.gap;
		if (!Number.isFinite(gap)) {
			throw new TypeError('snapTo(other, side, { gap }) wants a number for gap');
		}
		// The side, as the one axis the caller did not have to spell: a '+'
		// puts my low face on their high one and a positive gap pushes further
		// that way, and a '-' is the mirror of both.
		specs.push(alignSpec(axis, side[0] === '+'
			? { mine: 'min', theirs: 'max', offset: gap }
			: { mine: 'max', theirs: 'min', offset: -gap }, 'snapTo()'));
		return this._place(other, specs, 'snapTo()');
	}

	// The marker branch of `snapTo`: two named leaf nodes are moved to
	// coincide. See the long comment above `snapTo` for what a marker is and
	// why this never rotates.
	_snapToMarker(other, name, axes) {
		if (axes === null || typeof axes !== 'object') {
			throw new TypeError(
				`snapTo(other, ${JSON.stringify(name)}, axes) wants an object of axes as its third argument`);
		}
		if (Object.keys(axes).length > 0) {
			throw new TypeError(
				`snapTo(other, ${JSON.stringify(name)}, axes): a marker snap moves all three axes to `
				+ 'make the two markers coincide, so there is nothing left for axes or gap to say — '
				+ 'offset afterwards with position.x += ... instead.');
		}
		const mine = this.getObjectByName(name);
		const theirs = other.getObjectByName(name);
		if (mine === null || theirs === null) {
			throw new TypeError(
				`snapTo(other, ${JSON.stringify(name)}): no marker named ${JSON.stringify(name)} on `
				+ `${mine === null ? 'this piece' : 'the other piece'} — this piece's markers are `
				+ `${markerList(this)}, the other's are ${markerList(other)}.`);
		}
		if (other.parent !== this.parent) return this._snapMarkerInWorld(other, mine, theirs, name);
		const a = localPoint(this.parent, mine);
		const b = localPoint(other.parent, theirs);
		const p = this.position;
		p.set(p.x + (b[0] - a[0]), p.y + (b[1] - a[1]), p.z + (b[2] - a[2]));
		return this;
	}

	// The marker snap's world path, for two pieces under different parents —
	// `_placeInWorld`'s frame rule, applied to a point instead of a box.
	_snapMarkerInWorld(other, mine, theirs, name) {
		if (this._h === null || other._h === null) {
			throw new Error(
				`snapTo(other, ${JSON.stringify(name)}): these two hang from different parents, so they `
				+ 'are placed in world space — and world space is something a scene has. add() them first.');
		}
		const a = mine.getWorldPosition();
		const b = theirs.getWorldPosition();
		const inverse = invertMatrix3(worldMatrix3(this.parent));
		if (inverse === null) {
			throw new Error(
				`snapTo(other, ${JSON.stringify(name)}): something above this object is scaled to `
				+ 'nothing on an axis, so no local move produces the world one.');
		}
		const local = applyMatrix3(inverse, [b.x - a.x, b.y - a.y, b.z - a.z]);
		const p = this.position;
		p.set(p.x + local[0], p.y + local[1], p.z + local[2]);
		return this;
	}

	// **Flush with another object, without touching it** — the other half of
	// placing, and the one a side would be a lie about:
	//
	//   chimney.alignTo(ridge, { x: 'center' });
	//   sign.alignTo(door, { x: 'center', y: 'max' });
	//
	// The axes are the ones `snapTo` takes, spelled the same way: one word for
	// both faces, or the long `{ mine, theirs, offset }` whose defaults are a
	// min against a max. **An axis nobody names does not move**, which is what
	// makes this safe to reach for after a piece is already standing on the
	// floor — and why an empty options bag is refused rather than obeyed.
	//
	// A placement that *touches* is `snapTo`, so the faces are not named at the
	// top level here: `{ axis, mine, theirs, offset }` as four loose keys is
	// gone, and so is `world`.
	alignTo(other, axes = {}) {
		if (!(other instanceof Object3D)) {
			throw new TypeError('alignTo(other) wants another object as its first argument');
		}
		if (axes === null || typeof axes !== 'object') {
			throw new TypeError('alignTo(other, axes) wants an object of axes as its second argument');
		}
		const specs = alignSpecs(axes, 'alignTo()', AXIS_KEYS);
		if (specs.length === 0) {
			throw new TypeError(
				'alignTo(other, axes) wants the axes named — alignTo(other, { x: \'center\' }). '
				+ 'An axis nobody names does not move, so a call that names none is a call that '
				+ 'does nothing.');
		}
		return this._place(other, specs, 'alignTo()');
	}

	// The frame both verbs place in, chosen rather than asked for.
	//
	// Siblings are measured with `boundsInParent()` in the frame they share:
	// exact, no host call, and tight around a turned piece because the box was
	// built with that rotation in it. Anything else — a lean-to against a hall
	// in another group, a sign on a building, a lid on a crate someone else
	// parented — goes through world space, which is the only frame two parents
	// have in common.
	//
	// The caller never picks, because there is nothing to pick: the two paths
	// are the same move, and where both are available they agree. What differs
	// is only what is *possible*, and that is a fact about the objects.
	_place(other, specs, where) {
		if (other.parent !== this.parent) return this._placeInWorld(other, specs, where);
		const box = other.boundsInParent();
		if (box === null) throw new Error(`${where}: the object placed against draws nothing, so it has no box`);
		const mine = this.boundsInParent();
		if (mine === null) throw new Error(noBox(where));
		// One measurement for however many axes: a move along x cannot change
		// where this box's y faces are, so the steps are independent and there
		// is nothing to re-measure between them.
		for (const s of specs) {
			this.position[s.key] += box.edge(s.axis, s.theirs) + s.offset - mine.edge(s.axis, s.mine);
		}
		return this;
	}

	// The same sentence about two objects that do NOT share a parent.
	//
	// **The faces are world faces and the axes are world axes.** Both boxes come
	// from the host, in world space, and the step that closes the gap is worked
	// out there. What crosses back into this object's own frame is that step —
	// one vector through the inverse of its parents' rotation-and-scale — and a
	// translation converts exactly, whatever those parents are: a non-uniform
	// scale, a rotation of 30 degrees, an ancestor with both. So the piece lands
	// with its world faces where they were asked for, and `position` may be a
	// diagonal number that looks like nothing in particular. That is the frame
	// change, not a rounding error.
	//
	// The approximation is the one every box here has: a world box is
	// axis-aligned in *world*, so a piece turned 30 degrees is measured by the
	// upright box around it and touches by that box. `boundsInParent()` is the
	// tighter answer, which is why `_place` prefers it whenever the two objects
	// really are siblings. It costs two host calls where that form costs none.
	_placeInWorld(other, specs, where) {
		if (this._h === null || other._h === null) {
			throw new Error(
				`${where}: these two hang from different parents, so they are placed in world space — `
				+ 'and world space is something a scene has. add() them first.');
		}
		const mine = this.boundingBox();
		const theirs = other.boundingBox();
		if (mine === null) throw new Error(noBox(where));
		if (theirs === null) {
			throw new Error(`${where}: the object placed against draws nothing, so it has no box`);
		}
		// Every axis first, then one conversion. A parent's frame mixes the axes,
		// so converting a step per axis and adding the results up would not be
		// the same move — and for a turned parent it would not even be close.
		const step = [0, 0, 0];
		for (const s of specs) {
			step[s.i] = theirs.edge(s.axis, s.theirs) + s.offset - mine.edge(s.axis, s.mine);
		}
		const inverse = invertMatrix3(worldMatrix3(this.parent));
		if (inverse === null) {
			throw new Error(
				`${where}: something above this object is scaled to nothing on an axis, so no local `
				+ 'move produces the world one.');
		}
		const local = applyMatrix3(inverse, step);
		const p = this.position;
		p.set(p.x + local[0], p.y + local[1], p.z + local[2]);
		return this;
	}

	// **A run: N pieces edge to edge along one axis.** A wall of panels, a floor
	// of tiles, a fence line — the commonest thing a kit is asked for, and the
	// one shape the two align verbs had no word for.
	//
	//   wall.row('x', panels, { at: -3 });      // butted, starting at x = -3
	//   fence.row('z', posts, { gap: 1.4 });    // spaced, starting where the
	//                                           // first post already stands
	//
	// On the parent because a run has a cursor, and the cursor belongs to
	// whoever owns the sequence. The other half of it — "put me after that one"
	// — is already one `snapTo` call and needs no verb of its own.
	//
	// **The step is measured from each piece, never assumed.** A run of pieces
	// that are not all the same size closes up anyway, and a piece turned a
	// quarter turn steps by the side it now presents, because `boundsInParent()`
	// has the rotation in it. `gap` is that measured step plus a constant, so a
	// negative one laps the pieces over each other — which is what a course of
	// roof tiles is.
	//
	// Only the run axis moves: whatever the pieces were at on the other two is
	// what they stay at. `at` is where the run's low face goes, and leaving it
	// out starts the run at the first piece's own low face — "these follow that
	// one". A piece that is not a child yet is added, since a run is built out
	// of pieces going into this object anyway. For a run that grows the other
	// way, reverse the list.
	row(axis, pieces, { at, gap = 0 } = {}) {
		const key = ['x', 'y', 'z'][axisIndex(axis, 'row()')];
		const step = +gap;
		if (!Number.isFinite(step)) throw new TypeError('row(axis, pieces, { gap }) wants a number for gap');
		let cursor = at === undefined || at === null ? null : +at;
		if (cursor !== null && !Number.isFinite(cursor)) {
			throw new TypeError('row(axis, pieces, { at }) wants a number for at');
		}
		// Copied, so that `parent.row(axis, parent.children)` is not walking the
		// same list `add` splices.
		for (const piece of [...pieces]) {
			if (!(piece instanceof Object3D)) {
				throw new TypeError('row(axis, pieces) wants a list of objects to place');
			}
			if (piece.parent !== this) this.add(piece);
			const box = piece.boundsInParent();
			if (box === null) {
				throw new Error(
					`row(): ${piece.name ? `"${piece.name}"` : 'a piece'} draws nothing, so there is `
					+ 'no step to take from it — a run is measured piece by piece.');
			}
			const lo = box.edge(axis, 'min'), hi = box.edge(axis, 'max');
			if (cursor === null) cursor = lo;
			piece.position[key] += cursor - lo;
			cursor += (hi - lo) + step;
		}
		return this;
	}

	toJSON() {
		return {
			type: this.constructor.name,
			name: this._name,
			position: this.position.toJSON(),
			rotation: this.rotation.toJSON(),
			scale: this.scale.toJSON(),
			visible: this._visible,
			collides: this._collides,
			collisionOnly: this._collisionOnly,
			blocks: this._blocks,
			inScene: this._h !== null,
			children: this.children.length,
		};
	}
}

// -----------------------------------------------------------------------
// Placing: the shapes both verbs read, and the frame they choose between

// What `align` and everything written on top of it says when there is no box
// to read. One sentence rather than three, because it is one situation.
function noBox(where) {
	return `${where} needs a box, and this object draws nothing — it is a Group with no meshes `
		+ 'under it, or its geometry is not resident. Align a Mesh, or add one first.';
}

// The six sides `snapTo` takes, in the order its refusal lists them.
const SIDES = ['+x', '-x', '+y', '-y', '+z', '-z'];
const FACES = ['min', 'center', 'max'];

// What each verb reads out of the bag of axes. `gap` is `snapTo`'s alone,
// because a gap is a distance along a side and `alignTo` has no side.
const AXIS_KEYS = ['x', 'y', 'z'];
const SNAP_KEYS = ['x', 'y', 'z', 'gap'];

// The four loose keys `alignTo` used to take at the top level. Kept as a list
// so a script written the old way is told what replaced them instead of only
// that `axis` is not an option — true, and no help at all.
const FLAT_KEYS = ['axis', 'mine', 'theirs', 'offset'];

// One axis of a placement, out of either spelling:
//
//   'center'                   one word for both faces — centred on the other
//   { mine, theirs, offset }   the long form, defaulting to min-against-max
//
// `i` and `key` come along because every caller wants them and `axisIndex` is
// where a misspelt axis is refused by name.
function alignSpec(axis, value, where) {
	const i = axisIndex(axis, where);
	const spec = { axis, i, key: ['x', 'y', 'z'][i] };
	if (typeof value === 'string' && FACES.includes(value)) {
		return { ...spec, mine: value, theirs: value, offset: 0 };
	}
	if (value !== null && typeof value === 'object') {
		const { mine = 'min', theirs = 'max', offset = 0 } = value;
		// Refused here, by the verb, so the message names the axis and the
		// three words — `box.edge` would refuse it too, in the name of a
		// function the script never called.
		for (const [name, face] of [['mine', mine], ['theirs', theirs]]) {
			if (!FACES.includes(face)) {
				throw new TypeError(
					`${where}: ${axis}.${name} wants 'min', 'center' or 'max', not ${JSON.stringify(face)}`);
			}
		}
		return { ...spec, mine, theirs, offset: +offset };
	}
	throw new TypeError(
		`${where}: ${axis} wants 'min', 'center', 'max' or { mine, theirs, offset }, `
		+ `not ${JSON.stringify(value)}`);
}

// The axes one call named, in the order they will be applied. Both verbs come
// through here, and `snapTo` adds its one touching axis afterwards — which is
// the whole difference between them.
//
// A key that is not an axis is refused rather than ignored, because a misspelt
// one would otherwise be a placement that quietly did less than it said.
function alignSpecs(axes, where, allowed) {
	for (const key of Object.keys(axes)) {
		if (allowed.includes(key)) continue;
		if (key === 'world') {
			throw new TypeError(
				`${where}: there is no 'world' option any more — the frame comes from the two `
				+ "objects. Siblings are placed in the parent's frame and anything else in world "
				+ 'space, which is the only frame two parents share.');
		}
		if (FLAT_KEYS.includes(key)) {
			throw new TypeError(
				`${where}: '${key}' is not an option — name the axis it was about, as `
				+ "{ z: { mine: 'min', theirs: 'max', offset: 0 } }. For a placement that touches, "
				+ "that is snapTo(other, '+z').");
		}
		throw new TypeError(
			`${where}: no option named ${JSON.stringify(key)} — it takes ${allowed.join(', ')}`);
	}
	return AXIS_KEYS.filter(axis => axis in axes).map(axis => alignSpec(axis, axes[axis], where));
}

// The 3x3 that carries an offset in `node`'s frame out to world: every
// ancestor's rotation and scale, outermost first, and the identity for a null
// node — which is the frame of something parented to nothing.
//
// The translations are left out because an offset does not see them, and the
// scene root is in it like any other node: it has a transform and the host
// applies it.
function worldMatrix3(node) {
	const chain = [];
	for (let up = node; up; up = up.parent) chain.push(up);
	let m = [1, 0, 0, 0, 1, 0, 0, 0, 1];
	for (let k = chain.length - 1; k >= 0; k--) {
		const o = chain[k];
		m = multiplyMatrix3(m, localMatrix3(o.rotation, o.scale, o._q));
	}
	return m;
}

// `node`'s position in `ancestor`'s frame: every node's own translation, plus
// its rotation-and-scale applied to what was already carried, walking from
// `node` up to (not including) `ancestor` — `null` for the frame of a node
// parented to nothing. The point version of `boundsInParent()`'s walk, and
// what a marker snap measures with: no host call, so a marker on a detached
// tree is found exactly as a box is.
function localPoint(ancestor, node) {
	let p = [0, 0, 0];
	for (let n = node; n !== ancestor; n = n.parent) {
		const r = applyMatrix3(localMatrix3(n.rotation, n.scale, n._q), p);
		p = [r[0] + n.position.x, r[1] + n.position.y, r[2] + n.position.z];
	}
	return p;
}

// Every leaf `Object3D` under `object` with no mesh, for a marker snap's
// refusal — the vocabulary a script guessed a name wrong from, read back at
// it rather than left to be discovered by trial.
function markerNames(object) {
	const names = [];
	object.traverse(o => {
		if (o !== object && o.children.length === 0 && o._ref() === null && o.name) names.push(o.name);
	});
	return names;
}

function markerList(object) {
	const names = markerNames(object);
	return names.length ? names.map(n => `'${n}'`).join(', ') : '(none)';
}

// -----------------------------------------------------------------------
// Group

export class Group extends Object3D {}
