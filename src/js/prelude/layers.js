// three.c3 — LayeredMaterial: `CUSTOM_materials_layers` as a generated shading
// body.
//
// **This compiles nothing new about the renderer.** A layer stack is a fragment
// function that samples several images and mixes them, which is exactly what
// `shaders/material.shady`'s tier 2 already is — so this file writes shady and
// hands it to the same `H.createMaterial` a hand-written `ShaderMaterial` goes
// through. There is no layered pipeline, no second descriptor layout and no new
// push contract; `dispose`, `side`, `blending`, `repeat`, `offset` and `opacity`
// all arrive inherited, and `toJSON` reports the generated body, which is the
// thing worth reading when a stack renders wrong.
//
// ## Most of a layer is a constant, and that is what makes it cheap
//
// The obvious implementation pushes every layer's parameters as uniforms and
// loops over them in the shader. That implementation could not exist when this
// was written: the material push block had 52 bytes for uniforms, which is three
// float4s, and a stack of four would have been out of room before it had a single
// texture. It is 104 now (`shader/material_source.c3`) and the argument is
// unchanged — six float4s is still not a layer stack, and a description the
// generator can read is worth more than one the shader can loop over.
//
// It is also unnecessary, because the generator *knows* the description. A blend
// mode picks which expression is emitted rather than being compared at runtime;
// a mask channel becomes `.g`; `invert` becomes a `1.0 -`; `enabled: false`
// omits the layer and its samplers entirely; and a tint, an opacity and a uv
// scale are literals in the source. **Nothing spends push bytes unless the
// caller asks for it to be live** — `animated: true` on a layer promotes its
// tint and opacity to one float4, and that is the only thing the budget counts.
//
// So the ceiling on layers is the sampler budget rather than the uniform one,
// which is the right way round: images are what a stack is made of.

import { Texture } from './texture.js';
import { FrontSide } from './material.js';
import { ShaderMaterial } from './shader.js';
import {
	BLEND_BY_ORDINAL, CHANNEL_BY_ORDINAL, MASK_NONE, MASK_TEXTURE, MASK_VERTEX_COLOR,
} from './asset.js';

const H = globalThis.__three;

// How many samplers a material may declare on top of `map`, and how many bytes
// its uniforms may take.
//
// **Copies. `src/shader/material_source.c3` is the authority for both**, and the
// host refuses past either of them on its own — this side duplicates the numbers
// only to refuse in the caller's vocabulary. The host's message counts
// *textures*, which is correct for a hand-written shader and misleading here: a
// script that wrote nine layers did not write nine textures, it wrote nine
// layers that need eleven, and being told the second number without the first is
// being told the answer to a sum you cannot see.
//
// If they drift, the host still refuses. That is the floor under this, the same
// way `cull_for_side` is the floor under `Material._checkSide`.
//
// Nineteen is what the draw record's index row holds past `map` — the arithmetic
// is in `MATERIAL_TEXTURE_LIMIT`'s header and not repeated here. It was twelve
// against a guaranteed sixteen per-stage samplers; a material's images are slots
// of one device-wide array now, so what bounds a stack is the row and not the
// device. What belongs here is what a stack does when nineteen is still not
// enough, which is `SHEDDING`.
const TEXTURE_LIMIT = 19;
const UNIFORM_BUDGET = 104;

// A `float4` per animated layer — tint in rgb, opacity in a. Six of them fit and
// a seventh does not, which is the whole of the arithmetic.
const ANIMATED_LIMIT = Math.floor(UNIFORM_BUDGET / 16);

// How a layer combines with everything under it, in the extension's own
// vocabulary.
//
// **Strings rather than numbers, unlike `side` and `blending`.** Those two are
// numeric because Three.js is numeric and a script written from memory of
// Three.js has to work; there is no Three.js concept here to match, and the
// precedent that does exist is the extension's own JSON, which spells
// `"blendMode": "MULTIPLY"`. So a script reads the way the file it came from
// reads, and the importer has nothing to translate.
//
// Each entry is a function of `(a, b)` — what is below, and this layer — written
// as shady source. The result is then mixed back over `a` by the layer's mask,
// which is the extension's rule: `lerp(below, f(below, layer), mask)`.
const BLEND = {
	mix: (a, b) => b,
	multiply: (a, b) => `${a} * ${b}`,
	add: (a, b) => `${a} + ${b}`,
	subtract: (a, b) => `${a} - ${b}`,
	screen: (a, b) => `1.0 - (1.0 - ${a}) * (1.0 - ${b})`,
	// Component-wise, and written as a `lerp` over a `step` rather than as a
	// branch: a ternary on a float3 is not a thing, and `step(0.5, a)` is 1 where
	// the value below is light and 0 where it is dark — so the lerp picks the
	// doubled multiply under a dark base and the doubled screen under a light
	// one, which is what overlay means.
	overlay: (a, b) =>
		`lerp(2.0 * ${a} * ${b}, 1.0 - 2.0 * (1.0 - ${a}) * (1.0 - ${b}), step(0.5, ${a}))`,
	// Blender's own soft light rather than the W3C one, because the exporter this
	// extension comes from is Blender's and a mode that looked different in the
	// viewer than in the file it was authored in is worse than no mode at all.
	softLight: (a, b) =>
		`(1.0 - ${a}) * ${a} * ${b} + ${a} * (1.0 - (1.0 - ${a}) * (1.0 - ${b}))`,
	difference: (a, b) => `abs(${a} - ${b})`,
	darken: (a, b) => `min(${a}, ${b})`,
	lighten: (a, b) => `max(${a}, ${b})`,
};

// Which component of a mask texture a layer's weight is read from.
const CHANNELS = { r: 'r', g: 'g', b: 'b', a: 'a' };

// What a layer may say, so that anything else can be refused by name.
//
// A misspelled option on a sealed object silently does nothing, and a layer that
// quietly ignored `uvscale` would render at the wrong tiling with no complaint —
// the same failure `uniformsProxy` exists to prevent, one level up.
const LAYER_KEYS = new Set([
	'name', 'map', 'normal', 'emissive', 'emissiveFactor', 'tint', 'opacity',
	'blend', 'mask', 'maskSource', 'maskTexture', 'maskAttribute', 'invert', 'uvScale', 'uvOffset',
	'maskUvScale', 'maskUvOffset',
	'enabled', 'animated', 'roughness', 'metalness', 'metallicRoughness',
	'height', 'bump', 'heightBlend', 'heightOffset',
	'detailTexture', 'detailStrength', 'detailUvScale', 'detailUvOffset',
	'uvWindow',
]);

// Where a layer's weight comes from, in the extension's own two words.
//
// `mask` says which channel and this says which *thing* — a texture, or the
// mesh's own COLOR_0 attribute. It is a separate key rather than a magic value
// of `mask` because that is the shape `LayerMask` has in the file, so the
// importer translates rather than encodes, and because `mask: 'g'` means the
// same thing under both.
const MASK_SOURCES = new Set(['texture', 'vertexColor']);

// What the base material may say. Three of these are spelled the way
// `MeshLambertMaterial` and `ref.material` spell them rather than the way a layer
// does — `aoMap` and not `ao` — and the split is the point: `map`, `normal`,
// `mask` and `height` are the stack's own bottom row, while those three are the
// *core* material's maps being lent to a generated pipeline that has no built-in
// slots for them. A script carrying a glTF material across writes the same three
// words it would write for a plain material.
//
// `name` is for diagnostics only. A generated stack that sheds a map says which
// material shed it, and "LayeredMaterial" is not an answer in a level with eight
// of them.
//
// `vertex`, `uniforms` and `bounds` go through to ShaderMaterial as they are, and
// `prelude` runs at the top of the generated body. They are how a script adds a
// cut or a fold to a stack it imported instead of replacing the stack.
const TOP_KEYS = new Set([
	'map', 'normal', 'mask', 'layers', 'side', 'transparent', 'blending', 'opacity',
	'roughness', 'metalness', 'reflectance', 'height', 'bump',
	'metalnessRoughnessMap', 'aoMap', 'emissiveMap', 'name',
	'vertex', 'uniforms', 'bounds', 'prelude',
]);

// The parts of the extension this renderer parses and cannot evaluate, and the
// sentence each is refused with.
//
// **Refused rather than ignored, and that is the whole point of the table.** A
// value this accepted and dropped would be a material property that provably
// changes no pixel, and the script that set it would spend its next hour on the
// lighting rather than on the one line that says so. The refusal is where that
// hour is saved.
//
// One entry left, and it is the only one whose gap is in the *lighting* rather
// than in this file: roughness, metalness and their map blend per layer now, and
// a height map moves the uv under everything sampled after it. Subsurface needs
// a light transport that does not exist, so there is nothing for a layer to say
// it to.
const UNSUPPORTED = {
	subsurface: 'subsurface scattering needs a light transport this renderer does not have',
};

// A number as shady source.
//
// The decimal point is not cosmetic: `float3(1, 1, 1) * 8` is legal shady and
// `s.uv * 8` is legal too, but a literal that reads as an integer is one
// promotion rule away from surprising somebody, and the generated text is read by
// whoever is debugging the stack. Non-finite is refused rather than emitted —
// `NaN` is not a shady literal at all, and the compile error it causes points at
// generated code.
//
// **The shortest spelling that survives the round trip to float32**, which is the
// half worth explaining. Every number here ends up in a `float` in the shader, and
// most of them arrived as float32 already — a `baseColorFactor` read out of a glTF
// is a float widened to a double, so an opacity of 0.3 reaches this function as
// 0.30000001192092896. Printing that is correct and unreadable, and the generated
// body is the thing somebody reads when a stack looks wrong. So the precision is
// raised until the value parses back to the same float32, which prints `0.3` for
// that number and `0.1234568` for one that genuinely needs the digits. Nothing is
// lost: the device rounds to the same bits either way.
function num(v, what) {
	if (typeof v !== 'number' || !Number.isFinite(v)) {
		throw new TypeError(`${what} wants a finite number, not ${String(v)}`);
	}
	const f = Math.fround(v);
	for (let digits = 1; digits <= 9; digits++) {
		const text = f.toPrecision(digits);
		if (Math.fround(parseFloat(text)) === f) return decimal(text);
	}
	return decimal(String(f));
}

// A number's text with a decimal point in it, so the compiler reads a float rather than
// an int. `toPrecision` may answer in exponential form for a very small or very
// large value — `1.0e-7` — which is already a float literal and is left alone.
function decimal(text) {
	if (text.includes('.') || text.includes('e') || text.includes('E')) return text;
	return `${text}.0`;
}

function vec3(v, what) {
	if (!Array.isArray(v) || v.length !== 3) {
		throw new TypeError(`${what} wants three numbers, like [1, 0.5, 0.2]`);
	}
	return `float3(${v.map((c, i) => num(c, `${what}[${i}]`)).join(', ')})`;
}

function checkTexture(v, what) {
	if (v === null || v === undefined) return null;
	if (!(v instanceof Texture)) {
		throw new TypeError(`${what} wants a three.texture(path) or a three.DataTexture, or null for none`);
	}
	return v;
}

// A 0-to-1 number a layer stated, or null for one it left out.
//
// **Null rather than a default, and the pair is the reason.** glTF's own defaults
// for `metallicFactor` and `roughnessFactor` are 1 and 1, so filling them in here
// would turn `{ roughness: 0.2 }` — a layer asking to be smooth — into a layer
// that is also fully metallic, which is the trap the importer spent this long
// avoiding. A layer states what it states, and says nothing about the other.
function factor(v, what) {
	if (v === undefined || v === null) return null;
	if (typeof v !== 'number' || !Number.isFinite(v) || v < 0 || v > 1) {
		throw new TypeError(`${what} wants a number from 0 to 1, not ${String(v)}`);
	}
	return v;
}

// Whether a layer says anything about how light behaves on it, as opposed to
// what colour it is. Asked twice — once to decide whether the stack needs a
// second chain at all, and once per layer to decide whether it joins it.
function surfaces(layer) {
	return layer.roughness !== null || layer.metalness !== null
		|| layer.metallicRoughness !== null;
}

// `{ strength, distance }` — the extension's own two numbers, and Blender's Bump
// node's before that.
//
// **`distance` is in metres**, which is what it means in the file and in the node
// it came out of. `parallax_uv` solves the uv gradient per pixel, so it stays
// metres whatever the surface is tiled at rather than becoming a number that has
// to be retuned per mesh. They are the mesh's metres: the helpers multiply by
// `s.scale`, so a scaled copy's relief scales with it. `strength` is the 0-to-1 amount beside it, and the two
// multiply into the single depth the generated source carries — nothing needs
// them apart except the exporter, which is handed both.
//
// `steps` is this renderer's own, and only the material's bump takes it: above
// 1 the base height is ray-marched (`parallax_occlusion_uv`) rather than
// stepped once, so relief hides relief. A layer's height stays one step.
function readBump(raw, what, marches) {
	if (raw === null || raw === undefined) return { strength: 1, distance: 1, steps: 1, shadow: 0 };
	const keys = marches ? 'strength, distance, steps, shadow' : 'strength, distance';
	if (typeof raw !== 'object' || Array.isArray(raw)) {
		throw new TypeError(`${what}: bump wants { ${keys} }, like { distance: 0.05 }`);
	}
	for (const key of Object.keys(raw)) {
		if ((key === 'steps' || key === 'shadow') && !marches) {
			throw new TypeError(
				`${what}: bump.${key} is only on the material's own bump — a layer's height is one step`
			);
		}
		if (key !== 'strength' && key !== 'distance' && key !== 'steps' && key !== 'shadow') {
			throw new TypeError(`${what}: bump has no option called '${key}' — it takes ${keys}`);
		}
	}
	const strength = raw.strength ?? 1;
	const distance = raw.distance ?? 1;
	for (const pair of [['strength', strength], ['distance', distance]]) {
		if (typeof pair[1] !== 'number' || !Number.isFinite(pair[1])) {
			throw new TypeError(`${what}: bump.${pair[0]} wants a finite number, not ${String(pair[1])}`);
		}
	}
	const steps = raw.steps ?? 1;
	if (!Number.isInteger(steps) || steps < 1 || steps > 64) {
		throw new TypeError(`${what}: bump.steps wants a whole number from 1 to 64, not ${String(steps)}`);
	}
	const shadow = raw.shadow ?? 0;
	if (typeof shadow !== 'number' || !Number.isFinite(shadow) || shadow < 0 || shadow > 1) {
		throw new TypeError(`${what}: bump.shadow wants a number from 0 to 1, not ${String(shadow)}`);
	}
	return { strength, distance, steps, shadow };
}

// One layer, checked and reduced to the handful of facts the emitter needs.
//
// Everything the caller may have left out is filled in here rather than at the
// point of use, so the emitter below reads as a description of the *shader* and
// not as a pile of `??`s. `at` is the index and `label` is how a refusal names
// this layer — its own `name` when it has one, because a stack imported from a
// glTF carries the names an artist gave the layers and "layer 3" is a worse
// thing to be told than "layer 3 'moss'".
function readLayer(raw, at) {
	if (raw === null || typeof raw !== 'object') {
		throw new TypeError(`layer ${at} wants an object like { map, mask: 'r', blend: 'multiply' }`);
	}
	const label = typeof raw.name === 'string' && raw.name ? `layer ${at} '${raw.name}'` : `layer ${at}`;

	for (const key of Object.keys(raw)) {
		if (UNSUPPORTED[key] !== undefined) {
			throw new TypeError(`${label}: ${key} is not supported — ${UNSUPPORTED[key]}`);
		}
		if (!LAYER_KEYS.has(key)) {
			throw new TypeError(
				`${label} has no option called '${key}' — it takes ${[...LAYER_KEYS].join(', ')}`
			);
		}
	}

	const blend = raw.blend ?? 'mix';
	if (typeof blend !== 'string' || BLEND[blend] === undefined) {
		throw new TypeError(
			`${label}: '${String(blend)}' is not a blend mode — use one of ${Object.keys(BLEND).join(', ')}`
		);
	}

	// Where the weight comes from, and then which channel of it.
	//
	// **A vertex-colour mask is drawn rather than refused as of the draw buffer.**
	// It used to be the one refusal that was about the mesh rather than about the
	// shader — the loader read positions, normals and uv0 and stopped, and
	// `mesh.color` is per *instance*, one value for a whole copy and so not a thing
	// that can vary across a surface. What changed is that the geometry contract
	// moved out of the push block, so a fourth stream cost 8 bytes of a buffer
	// instead of 8 of the 128 bytes every material's uniforms were competing over.
	// `scene/asset.c3` uploads COLOR_0 and `s.vertex_mask` is what this reads —
	// which is 0 on a mesh that carries no COLOR_0 at all, so a layer masked this
	// way is off on an unpainted mesh rather than covering it.
	const source = raw.maskSource ?? 'texture';
	if (typeof source !== 'string' || !MASK_SOURCES.has(source)) {
		throw new TypeError(
			`${label}: maskSource is '${String(source)}' — it reads from a 'texture' or from 'vertexColor'`
		);
	}
	const maskAttribute = raw.maskAttribute ?? '';
	if (typeof maskAttribute !== 'string' || (maskAttribute !== '' && maskAttribute !== 'COLOR_0' && maskAttribute !== 'COLOR_1')) {
		throw new TypeError(
			`${label}: maskAttribute is '${String(maskAttribute)}' — use '', 'COLOR_0' or 'COLOR_1'`
		);
	}
	const vertexMask = source === 'vertexColor';

	const rawMask = raw.mask;
	let channel = null;
	if (rawMask !== null && rawMask !== undefined) {
		if (typeof rawMask !== 'string' || CHANNELS[rawMask] === undefined) {
			throw new TypeError(
				`${label}: mask wants which channel to read the weight from — 'r', 'g', 'b' or 'a'`
			);
		}
		channel = CHANNELS[rawMask];
	}

	const own = checkTexture(raw.maskTexture, `${label}: maskTexture`);
	// Two sources named at once is a contradiction rather than a precedence
	// question: whichever one this file picked, the other is a texture the caller
	// meant to be read and a binding that would be spent on nothing.
	if (own !== null && vertexMask) {
		throw new TypeError(
			`${label}: maskSource is 'vertexColor' and a maskTexture was given too — `
			+ 'the weight comes from one of them, so drop whichever is not meant'
		);
	}
	// A source named without a channel reads red, which is what a single-channel
	// mask painted into a colour attribute or a greyscale image is.
	if ((own !== null || vertexMask) && channel === null) channel = 'r';

	const uvScale = raw.uvScale === undefined ? [1, 1]
		: typeof raw.uvScale === 'number' ? [raw.uvScale, raw.uvScale]
		: raw.uvScale;
	if (!Array.isArray(uvScale) || uvScale.length !== 2) {
		throw new TypeError(`${label}: uvScale wants a number, or [u, v]`);
	}
	const uvOffset = raw.uvOffset ?? [0, 0];
	if (!Array.isArray(uvOffset) || uvOffset.length !== 2) {
		throw new TypeError(`${label}: uvOffset wants [u, v]`);
	}
	const maskUvScale = raw.maskUvScale === undefined ? [1, 1]
		: typeof raw.maskUvScale === 'number' ? [raw.maskUvScale, raw.maskUvScale]
		: raw.maskUvScale;
	if (!Array.isArray(maskUvScale) || maskUvScale.length !== 2) {
		throw new TypeError(`${label}: maskUvScale wants a number, or [u, v]`);
	}
	const maskUvOffset = raw.maskUvOffset ?? [0, 0];
	if (!Array.isArray(maskUvOffset) || maskUvOffset.length !== 2) {
		throw new TypeError(`${label}: maskUvOffset wants [u, v]`);
	}
	// Whether the scale and offset above are a window into the image or a tiling
	// of it. See `layerUv` for what changes and why the two cannot both be the
	// same pair of numbers.
	if (raw.uvWindow !== undefined && typeof raw.uvWindow !== 'boolean') {
		throw new TypeError(`${label}: uvWindow wants true or false, not ${String(raw.uvWindow)}`);
	}
	const uvWindow = raw.uvWindow === true;

	const tint = raw.tint ?? [1, 1, 1];
	if (!Array.isArray(tint) || tint.length !== 3) {
		throw new TypeError(`${label}: tint wants three numbers, like [0.9, 0.95, 1]`);
	}
	const opacity = raw.opacity ?? 1;
	if (typeof opacity !== 'number' || !Number.isFinite(opacity) || opacity < 0 || opacity > 1) {
		throw new TypeError(`${label}: opacity wants a number from 0 to 1, not ${String(raw.opacity)}`);
	}
	// **White when there is a texture and black when there is not**, which is the
	// one place this diverges from glTF's own default of black. In a file the
	// factor is always written, so the divergence never reaches an imported stack;
	// in a script `{ emissive: glow }` with no factor beside it means "this glows",
	// and glTF's default would answer that with a sampler bound, a lerp emitted and
	// a result multiplied by zero — a layer that costs a binding and emits nothing.
	const emissiveTexture = checkTexture(raw.emissive, `${label}: emissive`);
	const emissiveFactor = raw.emissiveFactor ?? (emissiveTexture !== null ? [1, 1, 1] : [0, 0, 0]);
	if (!Array.isArray(emissiveFactor) || emissiveFactor.length !== 3) {
		throw new TypeError(`${label}: emissiveFactor wants three numbers`);
	}

	// The other half of what a layer can say about its surface, and the half
	// that used to be refused. `metallicRoughness` is packed glTF's way — green
	// is roughness and blue is metalness — and the two factors multiply it,
	// exactly as they do on a core material.
	const metallicRoughness = checkTexture(raw.metallicRoughness, `${label}: metallicRoughness`);
	const roughness = factor(raw.roughness, `${label}: roughness`);
	const metalness = factor(raw.metalness, `${label}: metalness`);

	// The relief. `height` with no `bump` beside it takes the extension's own
	// defaults, which are a strength and a distance of 1 — a metre of relief,
	// which is a great deal of it and is what the file says when it says nothing.
	const height = checkTexture(raw.height, `${label}: height`);
	const { steps: _steps, shadow: _shadow, ...bump } = readBump(raw.bump, label, false);
	const heightBlend = raw.heightBlend ?? 0;
	if (typeof heightBlend !== 'number' || !Number.isFinite(heightBlend) || heightBlend < 0 || heightBlend > 1) {
		throw new TypeError(`${label}: heightBlend wants a number from 0 to 1, not ${String(raw.heightBlend)}`);
	}
	const heightOffset = raw.heightOffset ?? 0;
	if (typeof heightOffset !== 'number' || !Number.isFinite(heightOffset)) {
		throw new TypeError(`${label}: heightOffset wants a finite number, not ${String(raw.heightOffset)}`);
	}
	const detailTexture = checkTexture(raw.detailTexture, `${label}: detailTexture`);
	const detailStrength = raw.detailStrength ?? (detailTexture !== null ? 0.5 : 0);
	if (typeof detailStrength !== 'number' || !Number.isFinite(detailStrength) || detailStrength < 0 || detailStrength > 1) {
		throw new TypeError(`${label}: detailStrength wants a number from 0 to 1, not ${String(raw.detailStrength)}`);
	}
	const detailUvScale = raw.detailUvScale === undefined ? [1, 1]
		: typeof raw.detailUvScale === 'number' ? [raw.detailUvScale, raw.detailUvScale]
		: raw.detailUvScale;
	if (!Array.isArray(detailUvScale) || detailUvScale.length !== 2) {
		throw new TypeError(`${label}: detailUvScale wants a number, or [u, v]`);
	}
	const detailUvOffset = raw.detailUvOffset ?? [0, 0];
	if (!Array.isArray(detailUvOffset) || detailUvOffset.length !== 2) {
		throw new TypeError(`${label}: detailUvOffset wants [u, v]`);
	}

	return {
		at,
		label,
		name: typeof raw.name === 'string' ? raw.name : '',
		map: checkTexture(raw.map, `${label}: map`),
		normal: checkTexture(raw.normal, `${label}: normal`),
		emissive: emissiveTexture,
		emissiveFactor,
		metallicRoughness,
		roughness,
		metalness,
		height,
		bump,
		heightBlend,
		heightOffset,
		detailTexture,
		detailStrength,
		detailUvScale,
		detailUvOffset,
		// What the shader carries: one number, because that is all it needs. The
		// two survive separately beside it for the exporter, which writes the
		// extension's own pair back.
		depth: bump.strength * bump.distance,
		tint,
		opacity,
		blend,
		channel,
		vertexMask,
		maskAttribute,
		maskTexture: own,
		invert: raw.invert === true,
		uvScale,
		uvOffset,
		maskUvScale,
		maskUvOffset,
		uvWindow,
		enabled: raw.enabled !== false,
		animated: raw.animated === true,
		// Filled in by the emitter, which is the only thing that decides what a
		// binding is called. Nothing above this file spells a sampler name, for
		// the reason `MaterialBinding.FIRST_DECLARED` spells out about binding numbers.
		samplers: {},
	};
}

// The uv a layer's detail maps are sampled at.
//
// `surface` is `s.uv` for an ordinary stack and the parallax-shifted uv for one
// with a base height map, which is what makes a layer's tiling sit on the relief
// rather than beside it.
//
// `s.uv` already carries `material.repeat` and `material.offset` — the fragment
// stage applies them before the body runs (`shaders/material.shady`) — so this
// composes with them rather than replacing them: the material's transform moves
// the whole stack and a layer's own scale tiles that layer inside it. **The mask
// is deliberately not scaled by this.** A splat map describes where things are on
// a specific surface and tiling it would repeat the whole terrain; the detail
// maps are the things that want to repeat, which is the entire reason the two
// numbers are separate.
//
// **`uvWindow: true` turns the same two numbers into a window.** Without it a
// scale and an offset are one affine map, so tiling and windowing are the same
// axis and cannot both happen: `uvScale: 4` beside `uvOffset: [0, 0.5]` runs the
// uv from 0.5 to 4.5 and walks straight out of whatever band the offset put it
// in. With it the surface uv wraps to one tile first, so the scale is a band size
// and the offset is where that band starts — a terrain's four materials come out
// of one sheet, and the tiling is `material.repeat`, which is applied before the
// body runs and is therefore inside the `frac`.
function layerUv(layer, surface) {
	const [su, sv] = layer.uvScale;
	const [ou, ov] = layer.uvOffset;
	let uv = layer.uvWindow ? `frac(${surface})` : surface;
	if (su !== 1 || sv !== 1) uv = `${uv} * float2(${num(su, 'uvScale[0]')}, ${num(sv, 'uvScale[1]')})`;
	if (ou !== 0 || ov !== 0) uv = `${uv} + float2(${num(ou, 'uvOffset[0]')}, ${num(ov, 'uvOffset[1]')})`;
	return uv;
}

// The screen-space gradients of a windowed layer's uv, *unwrapped* — the ones
// the surface actually has, with no `frac` in them.
//
// **This is the whole of whether a window works**, and it is `stochastic_sample`'s
// rule for the same reason: `frac` jumps by a whole tile at every boundary, so the
// derivatives the hardware computes for itself are enormous exactly along the
// seams, which picks the smallest mip there and draws a blurred line around every
// tile. The gradients below are the wrap's own — the band's scale times the
// surface's — so every tap on a windowed layer is a `SampleGrad` with these.
function windowGradients(layer, surface, i) {
	const [su, sv] = layer.uvScale;
	const scale = su !== 1 || sv !== 1
		? ` * float2(${num(su, 'uvScale[0]')}, ${num(sv, 'uvScale[1]')})`
		: '';
	return [
		`    float2 gx${i} = ddx(${surface})${scale};`,
		`    float2 gy${i} = ddy(${surface})${scale};`,
	];
}

// The whole material, as shady.
//
// Returns the source and the sampler table beside it, because the two are
// decided together: a layer with no normal map declares no normal sampler, and a
// disabled layer declares nothing at all. Building the table separately would
// mean two places that have to agree about which images a stack actually uses,
// and a binding the layout declares and the draw never writes is undefined
// behaviour no validation layer reports.
//
// `stats` rides along: how many samplers the stack spends, how many parallax
// solves it does and how many taps a pixel can cost, which is the only way to
// read the price of a stack without disassembling it. `mat.stats` is where it
// surfaces.
//
// `prelude` is the caller's own statements, run before the stack reads anything.
function emit(base, layers, prelude = '') {
	const textures = {};
	const uniforms = {};
	const body = [];
	const stats = { layers: layers.length, samplers: 0, parallaxSolves: 0, taps: 0, sampleGradTaps: 0 };

	// **Every texture read this body makes is written here and nowhere else.**
	// What a sampler is spelled like — `s.textures.name.Sample(uv)` — is one decision, and a generated body that
	// named samplers in eleven places would be eleven edits to move. It is also
	// where the tap count comes from, which is the number that describes what a
	// stack costs a pixel.
	//
	// `grads` is `[gx, gy]` for a read whose uv the hardware cannot differentiate
	// for itself — a `frac` seam, or a uv only part of the quad computed.
	function read(name, at, grads) {
		stats.taps++;
		if (grads === undefined) return `s.textures.${name}.Sample(${at})`;
		stats.sampleGradTaps++;
		return `s.textures.${name}.SampleGrad(${at}, ${grads[0]}, ${grads[1]})`;
	}

	// Cleared rather than added to, because `emit` runs more than once on the same
	// layers: a stack over the sampler budget is shed and emitted again, and a
	// `samplers.height` left over from the attempt before would name a binding the
	// generated module no longer declares — which `LayerView` would then read
	// through and `addMaterialLayer` would resolve to nothing.
	for (const layer of layers) layer.samplers = {};

	// The shared mask, declared once however many layers read a channel of it.
	// That is the economy the extension's per-layer `channel` field is for: four
	// layers over one RGBA image is one sampler, and four separate greyscale
	// masks is four.
	const sharing = layers.filter(l => l.channel !== null && l.maskTexture === null && !l.vertexMask);
	const shared = sharing.length > 0;
	if (shared) {
		// **Refused rather than left to start white.** An undeclared sampler is
		// bound to the 1x1 opaque white image (`render/bind.c3`), so a channel read
		// off a mask nobody supplied is a weight of exactly 1 — every layer covering
		// everything, in stack order, with only the last one visible. That renders
		// as "the blend modes do not work" and sends whoever is reading it to this
		// file, when what actually happened is that a texture was left out one call
		// higher up.
		if (base.mask === null) {
			throw new TypeError(
				`${sharing.map(l => l.label).join(', ')} read a channel of the shared mask and no `
				+ '`mask` texture was given — pass one, or give the layer its own `maskTexture`'
			);
		}
		textures.layer_mask = base.mask;
	}

	const anyNormal = base.normal !== null || layers.some(l => l.normal !== null);
	const anyEmissive = layers.some(l => l.emissive !== null || l.emissiveFactor.some(c => c !== 0));
	// Whether anything in the stack has an opinion about how light behaves here,
	// as opposed to what colour it finds. A stack with none pays nothing: no
	// second chain, and `standard` reads the material's own pair exactly as it
	// did before a layer could say anything about it. The base's own
	// metallic-roughness map joins that question, because it is the bottom of the
	// same chain.
	const anySurface = base.metallicRoughness !== null || layers.some(l => surfaces(l));

	body.push('fn float3 shade(Surface s)');
	body.push('{');

	// The caller's statements come first, so a `discard` there costs the pixel no
	// taps and a write to `s` reaches every read below. They sit in a block of
	// their own so their locals cannot meet the generated ones. Spliced in without
	// re-indenting, because the compiler's columns are the caller's. The first
	// `#line` numbers them from 1 as `prelude`, so a diagnostic names the caller's
	// line. The second puts back the generated numbering, which is the line of
	// `mat.fragment`.
	if (prelude.trim().length > 0) {
		body.push('    {');
		body.push('#line 1 "prelude"');
		for (const line of prelude.split('\n')) body.push(line.replace(/\r$/, ''));
		body.push(`#line ${body.length + 2} "material"`);
		body.push('    }');
	}

	// The uv everything on this surface is sampled at.
	//
	// **A base height map moves it, and then it moves for everything** — the base
	// colour, the base normal, the shared mask and every layer's own tiling.
	// Relief is a property of the surface rather than of one image on it, so a
	// stack whose mask stayed put while its colour slid would come apart at
	// exactly the grazing angles parallax exists for.
	//
	// The height is sampled at the *unshifted* uv, because that is the one step
	// this does: the pixel asks what is under it and the answer says where to
	// look instead.
	let surface = 's.uv';
	// Where a mask is sampled, and it is **not** `surface`. A mask describes one
	// specific surface — where the mud is on this terrain — while every other image
	// in a stack is a pattern laid across it, so a stack whose base map wants
	// `material.repeat = [12, 12]` would otherwise get twelve copies of its splat
	// map with it. `s.mesh_uv` is the mesh's own uv with the material's transform
	// left off, which is what a mask has always meant.
	let mask_uv = 's.mesh_uv';
	let albedo = 's.albedo';
	// Whether anything reads a mask, so that the second parallax below is emitted
	// only for a stack that has one.
	const anyMask = shared || layers.some(l => l.maskTexture !== null);
	// **One solve for the whole surface.** How far a metre of relief moves this
	// pixel is a property of the surface and the view, so it is the same answer
	// for the base height and for every layer that carries one; only the height
	// and the depth change, and those are a multiply-add each (`parallax_step`).
	// The deepest relief on the stack is what the fade is measured against — see
	// `parallax_shift` — because a layer with more relief than the base must not
	// be faded out by the base's.
	// A marched base height solves its own frame, so it is not one of these.
	const marched = base.height !== null && base.depth !== 0 && base.bump.steps > 1;
	const reliefs = [];
	if (base.height !== null && base.depth !== 0 && !marched) reliefs.push(Math.abs(base.depth));
	for (const l of layers) if (l.height !== null && l.depth !== 0) reliefs.push(Math.abs(l.depth));
	const deepest = reliefs.length === 0 ? 0 : Math.max(...reliefs);
	if (deepest !== 0) {
		stats.parallaxSolves++;
		body.push(
			`    float2 pshift = parallax_shift(s, ddx(s.uv), ddy(s.uv), `
			+ `${num(deepest, 'LayeredMaterial: bump')});`
		);
	}
	if (marched) {
		textures.base_height_map = base.height;
		// A tap per step at most; the march fades to none where it cannot be seen.
		stats.taps += base.bump.steps;
		stats.sampleGradTaps += base.bump.steps;
		const depthLit = num(base.depth, 'LayeredMaterial: bump');
		if (base.bump.shadow > 0) {
			body.push(
				`    float2 bdx = ddx(s.uv);`,
				`    float2 bdy = ddy(s.uv);`,
				`    float bh;`,
				`    float3 bdu;`,
				`    float3 bdv;`,
				`    float bpx;`,
				`    bool bhb;`,
				`    bool bhh;`,
				`    float2 puv = parallax_occlusion_uv(s, s.textures.base_height_map, s.uv, bdx, bdy, ddx(s.position), ddy(s.position), ${depthLit}, ${base.bump.steps}u, bh, bdu, bdv, bpx, bhb, bhh);`,
				`    if (bhb && push.frame[0].lighting.y > 0.0) {`,
				`        Light bsun = frame_sun(push.frame);`,
				`        if (bsun.meta.z == LIGHT_DIRECTIONAL) {`,
				`            float breach;`,
				`            float3 btoward = light_toward(bsun.direction, s.position, breach);`,
				`            float blit = parallax_self_shadow_basis(s.normal, bdu, bdv, bpx, s.textures.base_height_map, puv, bdx, bdy, ${depthLit} * s.scale, bh, bhh, btoward);`,
				`            s.shadow *= lerp(1.0, blit, ${num(base.bump.shadow, 'LayeredMaterial: bump.shadow')});`,
				`        }`,
				`    }`
			);
		} else {
			body.push(
				`    float bh;`,
				`    float2 puv = parallax_occlusion_uv(s, s.textures.base_height_map, s.uv, ddx(s.uv), ddy(s.uv), `
				+ `${depthLit}, ${base.bump.steps}u, bh);`
			);
		}
		if (anyMask) {
			body.push(`    float2 muv = s.mesh_uv + parallax_mesh_shift(puv - s.uv);`);
			mask_uv = 'muv';
		}
		surface = 'puv';
		albedo = 'base_albedo(s, puv)';
	} else if (base.height !== null && base.depth !== 0) {
		textures.base_height_map = base.height;
		body.push(
			`    float bh = ${read('base_height_map', 's.uv')}.r;`
		);
		body.push(
			`    float2 puv = parallax_step(s.uv, pshift, bh, `
			+ `${num(base.depth, 'LayeredMaterial: bump')});`
		);
		// The same relief, in the mesh's own uv. One height and one depth, so it is
		// the same physical displacement — `material.repeat` is the only thing
		// between the two coordinate systems, which is what `parallax_mesh_shift`
		// divides out.
		if (anyMask) {
			body.push(
				`    float2 muv = parallax_step(s.mesh_uv, parallax_mesh_shift(pshift), bh, `
				+ `${num(base.depth, 'LayeredMaterial: bump')});`
			);
			mask_uv = 'muv';
		}
		surface = 'puv';
		// `s.albedo` was sampled at `s.uv` by the template before this body ran, so
		// the base colour is the one thing parallax cannot reach by moving a uv —
		// it has to be built again. `base_albedo` is the template's own line.
		albedo = 'base_albedo(s, puv)';
	}

	// `s.albedo` is the base colour factor times `map` times the instance's own
	// colour, already assembled by the template. So the bottom of the stack costs
	// nothing here and a `LayeredMaterial` with no layers at all shades exactly as
	// a MeshLambertMaterial does.
	// One for `base_color_map`, whether the template sampled it into `s.albedo`
	// or this body reads it again at the moved uv. `base_albedo` is the template's
	// own line and reads binding 0, which is why it is counted here and not read
	// through the accessor above.
	stats.taps++;
	body.push(`    float3 c = ${albedo};`);
	const usesColor1Mask = layers.some(l => l.vertexMask && l.maskAttribute === 'COLOR_1')
		&& !layers.some(l => l.vertexMask && l.maskAttribute !== 'COLOR_1');
	if (usesColor1Mask) {
		body.push('    c *= s.vertex_color.rgb;');
	}
	const anyHeightBlend = layers.some(l => l.heightBlend > 0);
	if (anyHeightBlend) {
		if (base.height !== null) {
			textures.base_height_map = base.height;
			// Sample at `surface` so far-distance POM fade never pops height-blending.
			body.push(`    float hb_base = ${read('base_height_map', surface)}.r;`);
		} else {
			body.push('    float hb_base = 0.5;');
		}
	}

	// The core material's other three maps.
	//
	// **They are here because a generated pipeline has no built-in slots.**
	// The built-in look reads a normal, a metallic-roughness, an occlusion and an
	// emissive map from four fixed slots and `MeshLambertMaterial` fills them in;
	// a generated body gets none of them, so a stack that wanted the file's
	// occlusion map had nowhere
	// to put it and an imported material quietly lost all three. Each costs a
	// sampler of the same budget a layer's maps come out of, which is the honest
	// price and is why `MATERIAL_TEXTURE_LIMIT` went to twelve in the same change.
	//
	// The emissive one multiplies `s.emissive` in place rather than being added at
	// the end: `s.emissive` is `material.emissive` times `material.emissiveIntensity`
	// and glTF's rule is that the texture multiplies the factor, so the material's
	// own two numbers stay the way to turn the glow up. `Surface` is a by-value
	// parameter — `material.shady`'s own `standard` overloads are built out of
	// writing to it — so the copy this body holds is its own.
	if (base.emissive !== null) {
		textures.base_emissive_map = base.emissive;
		body.push(`    s.emissive *= ${read('base_emissive_map', surface)}.rgb;`);
	}
	// 1 where the file has no occlusion map, which is the value the three shorter
	// `standard` overloads hand in — so a stack without one generates exactly the
	// line it generated before this existed.
	let ao = '1.0';
	if (base.ao !== null) {
		textures.base_ao_map = base.ao;
		body.push(`    float ao = ${read('base_ao_map', surface)}.r;`);
		ao = 'ao';
	}
	if (anyEmissive) body.push('    float3 e = float3(0.0, 0.0, 0.0);');
	// The second chain, starting where the first one does: at what the material
	// itself says. `material.roughness` and `material.metalness` are the bottom of
	// the stack for these two exactly as the base colour is for the first, and the
	// base's own map varies them per texel the way glTF says it does — green is
	// roughness, blue is metalness, and the material's factors multiply it.
	if (anySurface) {
		if (base.metallicRoughness !== null) {
			textures.base_surface_map = base.metallicRoughness;
			body.push(`    float2 bmr = ${read('base_surface_map', surface)}.gb;`);
			body.push('    float rough = s.roughness * bmr.x;');
			body.push('    float metal = s.metalness * bmr.y;');
		} else {
			body.push('    float rough = s.roughness;');
			body.push('    float metal = s.metalness;');
		}
	}
	if (anyNormal) {
		// Flat, in tangent space: 0.5 is "no tilt" on the x and y axes and 1.0 is
		// straight out along z. The layers lerp *texels* over this and one
		// `mapped_normal` decodes the result, which is one cotangent frame for the
		// whole stack rather than one per layer.
		if (base.normal !== null) {
			textures.base_normal_map = base.normal;
			body.push(`    float3 nt = ${read('base_normal_map', surface)}.rgb;`);
		} else {
			body.push('    float3 nt = float3(0.5, 0.5, 1.0);');
		}
	}
	if (shared) body.push(`    float4 mask = ${read('layer_mask', mask_uv)};`);

	// When a stack has two or more masked textured layers (terrain splat maps,
	// multi-biome blends), most pixels have zero weight on most layers. Guarding
	// each masked textured layer on `w > 0.001` with explicit surface gradients
	// computed once outside the branches skips its texture fetches on zero-weight
	// quads without breaking mip selection. Single-layer stacks stay on plain
	// `Sample` with no extra derivatives.
	const layerActive = (l) => (
		l.animated || l.map !== null || l.tint.some(c => c !== 1)
		|| l.normal !== null
		|| l.emissive !== null || l.emissiveFactor.some(c => c !== 0)
		|| surfaces(l)
	);
	const layerMasked = (l) => l.vertexMask || l.maskTexture !== null || l.channel !== null || l.animated;
	const layerHasTaps = (l) => (
		l.map !== null || l.normal !== null || l.emissive !== null
		|| l.metallicRoughness !== null
		|| (l.height !== null && (l.depth !== 0 || l.heightBlend > 0))
		|| (l.detailTexture !== null && l.detailStrength > 0)
	);
	const skippableCount = layers.filter(l => layerActive(l) && layerMasked(l) && layerHasTaps(l)).length;
	const skipZeroWeight = skippableCount >= 2;
	const needSurfaceGrad = skipZeroWeight
		&& layers.some(l => layerActive(l) && layerMasked(l) && layerHasTaps(l)
			&& (!l.uvWindow || (l.detailTexture !== null && l.detailStrength > 0)));
	if (needSurfaceGrad) {
		body.push(`    float2 sdx = ddx(${surface});`);
		body.push(`    float2 sdy = ddy(${surface});`);
	}

	for (const layer of layers) {
		const i = layer.at;
		let uv = layerUv(layer, surface);
		const grad = layer.uvWindow;
		body.push('');
		body.push(`    // ${layer.label}${layer.blend === 'mix' ? '' : `, ${layer.blend}`}`);

		// What this layer has to say, before anything is emitted for it.
		//
		// **A layer states a colour when it has one to state**, and white is not
		// one: it is what `baseColorFactor` defaults to in the file and what a
		// script leaves out, so a layer with no `map` and no tint is a layer that
		// said nothing about colour rather than one that asked for white paint.
		// Emitting `lerp(c, white, w)` for it was wrong in both directions — a
		// glow-only layer bleached whatever was under it, and a detail-normal layer
		// did the same while looking like the mask was inverted. A stack that
		// really does want white paint says so with a texture; `blend: 'mix'` over
		// a white `map` is the same thing and is visible in the description.
		const paints = layer.animated || layer.map !== null || layer.tint.some(c => c !== 1);
		const shapes = layer.normal !== null;
		const glows = layer.emissive !== null || layer.emissiveFactor.some(c => c !== 0);
		const rough = surfaces(layer);
		if (!paints && !shapes && !glows && !rough) {
			// Left in the source rather than dropped silently. A stack imported from
			// a file has one of these wherever a layer states only something this
			// renderer has no equation for — subsurface is the one left — and reading
			// "nothing to apply" in the generated body is what tells whoever is
			// debugging it that the layer arrived and was understood, rather than
			// that the importer lost it.
			//
			// A height map alone lands here too, and correctly: parallax moves the uv
			// a layer samples *its own* maps at, so a layer with relief and no images
			// has moved nothing.
			body.push(`    // nothing to apply — no map, tint, normal, emissive or surface`);
			continue;
		}

		const skip = skipZeroWeight && layerMasked(layer) && layerHasTaps(layer);
		const [su, sv] = layer.uvScale;
		const scaledGrad = skip && !grad && (su !== 1 || sv !== 1);
		const grads = grad || scaledGrad ? [`gx${i}`, `gy${i}`] : (skip ? ['sdx', 'sdy'] : undefined);
		const tap = (name, at) => read(name, at, grads);

		// The gradients a window samples with, declared once for the layer and
		// before anything reads them. Nothing is emitted for a layer that has no
		// window, which is every layer written before this existed.
		if (grad) body.push(...windowGradients(layer, surface, i));

		// The weight. A layer with no mask at all is visible everywhere, which is
		// the extension's own default and is what a full-coverage tint or a
		// straight overlay wants.
		let w = '1.0';
		if (layer.vertexMask) {
			// No sampler and no binding: the attribute is interpolated across the
			// triangle and arrives in `Surface`. This is the one mask that costs
			// nothing but the stream the mesh already carries.
			//
			// **`vertex_mask` and not `vertex_color`**, which are the same varying
			// read with two different identities: a missing tint is white and a
			// missing mask is 0. One material drawn on a painted mesh and an
			// unpainted one is the ordinary case in a level — the same wood material
			// on a mossy root and on a deck nobody painted — and through
			// `vertex_color` the second one comes back covered in the layer, because
			// white is full weight. Blender's Colour Attribute node reads 0 for an
			// attribute the mesh does not carry, which is what the artist saw.
			w = `s.vertex_mask.${layer.channel}`;
		} else if (layer.maskTexture !== null) {
			const name = `layer${i}_mask`;
			textures[name] = layer.maskTexture;
			layer.samplers.mask = name;
			const [msu, msv] = layer.maskUvScale;
			const [mou, mov] = layer.maskUvOffset;
			let mcoord = mask_uv;
			if (msu !== 1 || msv !== 1) {
				mcoord = `${mcoord} * float2(${num(msu, `${layer.label}: maskUvScale[0]`)}, ${num(msv, `${layer.label}: maskUvScale[1]`)})`;
			}
			if (mou !== 0 || mov !== 0) {
				mcoord = `${mcoord} + float2(${num(mou, `${layer.label}: maskUvOffset[0]`)}, ${num(mov, `${layer.label}: maskUvOffset[1]`)})`;
			}
			w = `${read(name, mcoord)}.${layer.channel}`;
		} else if (layer.channel !== null) {
			w = `mask.${layer.channel}`;
		}
		if (layer.invert) w = `1.0 - ${w}`;

		// The opacity rides on the weight rather than on the colour, so that a
		// half-opaque layer fades towards what is under it instead of towards
		// black — which is what `opacity` means everywhere else in this API.
		if (layer.animated) {
			uniforms[`layer${i}_params`] = [...layer.tint, layer.opacity];
			layer.samplers.params = `layer${i}_params`;
			w = `(${w}) * s.uniforms.layer${i}_params.a`;
		} else if (layer.opacity !== 1) {
			w = `(${w}) * ${num(layer.opacity, `${layer.label}: opacity`)}`;
		}

		body.push(`    float w${i} = ${w};`);
		const indent = skip ? '        ' : '    ';
		if (skip) {
			body.push(`    if (w${i} > 0.001) {`);
			if (scaledGrad) {
				const scale = `float2(${num(su, 'uvScale[0]')}, ${num(sv, 'uvScale[1]')})`;
				body.push(`${indent}float2 gx${i} = sdx * ${scale};`);
				body.push(`${indent}float2 gy${i} = sdy * ${scale};`);
			}
		}

		// Detail noise breakup strictly inside (0, 1), keeping pure 0/1 masks crisp.
		const hasDetail = layer.detailTexture !== null && layer.detailStrength > 0;
		if (hasDetail) {
			const dname = `layer${i}_detail`;
			textures[dname] = layer.detailTexture;
			layer.samplers.detail = dname;
			const [dsu, dsv] = layer.detailUvScale;
			const [dou, dov] = layer.detailUvOffset;
			let dcoord = surface;
			if (dsu !== 1 || dsv !== 1) {
				dcoord = `${dcoord} * float2(${num(dsu, `${layer.label}: detailUvScale[0]`)}, ${num(dsv, `${layer.label}: detailUvScale[1]`)})`;
			}
			if (dou !== 0 || dov !== 0) {
				dcoord = `${dcoord} + float2(${num(dou, `${layer.label}: detailUvOffset[0]`)}, ${num(dov, `${layer.label}: detailUvOffset[1]`)})`;
			}
			let dgrads;
			if (skip) {
				if (dsu !== 1 || dsv !== 1) {
					const dscale = `float2(${num(dsu, `${layer.label}: detailUvScale[0]`)}, ${num(dsv, `${layer.label}: detailUvScale[1]`)})`;
					body.push(`${indent}float2 dgx${i} = sdx * ${dscale};`);
					body.push(`${indent}float2 dgy${i} = sdy * ${dscale};`);
					dgrads = [`dgx${i}`, `dgy${i}`];
				} else {
					dgrads = ['sdx', 'sdy'];
				}
			}
			body.push(`${indent}float dt${i} = ${read(dname, dcoord, dgrads)}.r;`);
			body.push(`${indent}w${i} = saturate(w${i} + (dt${i} - 0.5) * ${num(layer.detailStrength, `${layer.label}: detailStrength`)} * (1.0 - abs(2.0 * w${i} - 1.0)) * 2.0);`);
		}

		// This layer's own relief, on top of whatever the base already shifted.
		// Local to the layer: it moves this layer's map, normal, emissive and
		// metallic-roughness and nothing else, because that is where the extension
		// puts a per-layer height and it is the only reading under which two layers
		// can each have their own.
		const sampleLayerHeight = layer.height !== null && (layer.depth !== 0 || layer.heightBlend > 0);
		if (sampleLayerHeight) {
			const name = `layer${i}_height`;
			textures[name] = layer.height;
			layer.samplers.height = name;
			if (layer.depth !== 0) {
				body.push(`${indent}float2 uv${i} = ${uv};`);
				const shift = su !== 1 || sv !== 1
					? `pshift * float2(${num(su, 'uvScale[0]')}, ${num(sv, 'uvScale[1]')})`
					: 'pshift';
				if (layer.heightBlend > 0) {
					body.push(`${indent}float lh${i} = ${tap(name, `uv${i}`)}.r;`);
					body.push(
						`${indent}uv${i} = parallax_step(uv${i}, ${shift}, lh${i}, ${num(layer.depth, `${layer.label}: bump`)});`
					);
				} else {
					body.push(
						`${indent}uv${i} = parallax_step(uv${i}, ${shift}, `
						+ `${tap(name, `uv${i}`)}.r, ${num(layer.depth, `${layer.label}: bump`)});`
					);
				}
				uv = `uv${i}`;
			} else {
				body.push(`${indent}float lh${i} = ${tap(name, uv)}.r;`);
			}
		}

		if (layer.heightBlend > 0) {
			const lhExpr = sampleLayerHeight ? `lh${i}` : (hasDetail ? `dt${i}` : '0.5');
			const hbDepth = 0.35 + (0.04 - 0.35) * layer.heightBlend;
			const offsetLit = num(layer.heightOffset, `${layer.label}: heightOffset`);
			const depthLit = num(hbDepth, `${layer.label}: heightBlend`);
			body.push(`${indent}float hb_m${i} = w${i};`);
			body.push(`${indent}float hb_a${i} = hb_base + (1.0 - hb_m${i});`);
			body.push(`${indent}float hb_b${i} = ${lhExpr} + ${offsetLit} + hb_m${i};`);
			body.push(`${indent}float hb_ma${i} = max(hb_a${i}, hb_b${i}) - ${depthLit};`);
			body.push(`${indent}float hb_wa${i} = max(hb_a${i} - hb_ma${i}, 0.0);`);
			body.push(`${indent}float hb_wb${i} = max(hb_b${i} - hb_ma${i}, 0.0);`);
			body.push(`${indent}float hb_w${i} = hb_wb${i} / max(hb_wa${i} + hb_wb${i}, 1.0e-5);`);
			body.push(`${indent}hb_w${i} *= smoothstep(0.0, 0.02, hb_m${i});`);
			body.push(`${indent}hb_w${i} = lerp(hb_w${i}, 1.0, smoothstep(0.95, 1.0, hb_m${i}));`);
			body.push(`${indent}w${i} = hb_w${i};`);
			body.push(`${indent}hb_base = lerp(hb_base, ${lhExpr}, w${i});`);
		}

		// This layer's own colour, before it is blended with what is below. Only
		// emitted when the layer states one — see `paints` above.
		if (paints) {
			const parts = [];
			if (layer.animated) {
				parts.push(`s.uniforms.layer${i}_params.rgb`);
			} else if (layer.tint.some(c => c !== 1)) {
				parts.push(vec3(layer.tint, `${layer.label}: tint`));
			}
			if (layer.map !== null) {
				const name = `layer${i}_map`;
				textures[name] = layer.map;
				layer.samplers.map = name;
				parts.push(`${tap(name, uv)}.rgb`);
			}
			body.push(`${indent}float3 b${i} = ${parts.join(' * ')};`);
			body.push(`${indent}c = lerp(c, ${BLEND[layer.blend](`c`, `b${i}`)}, w${i});`);
		}

		if (layer.normal !== null) {
			const name = `layer${i}_normal`;
			textures[name] = layer.normal;
			layer.samplers.normal = name;
			// The texels are mixed, not the decoded directions. Two normals
			// averaged after decoding drift off the unit sphere and have to be
			// renormalized per layer; mixing what was sampled costs one lerp and
			// leaves exactly one decode at the bottom.
			body.push(`${indent}nt = lerp(nt, ${tap(name, uv)}.rgb, w${i});`);
		}
		if (layer.emissive !== null || layer.emissiveFactor.some(c => c !== 0)) {
			const emissive = [];
			if (layer.emissiveFactor.some(c => c !== 1)) {
				emissive.push(vec3(layer.emissiveFactor, `${layer.label}: emissiveFactor`));
			}
			if (layer.emissive !== null) {
				const name = `layer${i}_emissive`;
				textures[name] = layer.emissive;
				layer.samplers.emissive = name;
				emissive.push(`${tap(name, uv)}.rgb`);
			}
			body.push(`${indent}e = lerp(e, ${emissive.join(' * ')}, w${i});`);
		}

		// The second chain: roughness and metalness, mixed by the same weight and
		// through the same blend mode as the colour.
		//
		// **The same blend mode, deliberately.** Every entry in `BLEND` is
		// arithmetic that works on a scalar as well as it does on a float3, and a
		// layer that multiplies its colour down almost always means to multiply its
		// roughness the same way — moss over stone is one statement, not two. Two
		// rules where one will do is a thing to look up rather than a thing to know.
		if (rough) {
			if (layer.metallicRoughness !== null) {
				const name = `layer${i}_surface`;
				textures[name] = layer.metallicRoughness;
				layer.samplers.metallicRoughness = name;
				// glTF's packing, unchanged: green is roughness and blue is metalness,
				// and red is the occlusion channel this renderer has no term for.
				body.push(`${indent}float2 mr${i} = ${tap(name, uv)}.gb;`);
			}
			const pair = [
				['rough', 'roughness', layer.roughness, `mr${i}.x`],
				['metal', 'metalness', layer.metalness, `mr${i}.y`],
			];
			for (const [into, what, given, sampled] of pair) {
				const parts = [];
				// The factor multiplies the map, which is glTF's own rule — and a
				// factor of 1 beside a map is the map, so it is left out of the source
				// rather than written as a multiply by one.
				if (given !== null && (layer.metallicRoughness === null || given !== 1)) {
					parts.push(num(given, `${layer.label}: ${what}`));
				}
				if (layer.metallicRoughness !== null) parts.push(sampled);
				if (parts.length === 0) continue;
				body.push(`${indent}float ${into}${i} = ${parts.join(' * ')};`);
				body.push(`${indent}${into} = lerp(${into}, ${BLEND[layer.blend](into, `${into}${i}`)}, w${i});`);
			}
		}

		if (skip) body.push('    }');
	}

	body.push('');
	// Back onto the surface, because `standard` is what reads them and it reads
	// them off `s`. Clamped once here for the blend modes that can leave the range
	// — `add` and `screen` both can — which is the same clamp `setSurface` applies
	// at the other door into these two numbers.
	if (anySurface) {
		body.push('    s.roughness = saturate(rough);');
		body.push('    s.metalness = saturate(metal);');
	}
	// `mapped_normal` is the template's own — a tangent frame rebuilt per pixel
	// from the screen-space derivatives, because no mesh here carries tangents.
	// Without a normal map anywhere in the stack there is nothing to decode and
	// the interpolated normal is used as it arrives.
	body.push(anyNormal ? '    float3 n = mapped_normal(s, nt);' : '    float3 n = s.normal;');
	// `standard(s, c, n)` rather than `c * lambert(n)`: the blended colour and the
	// mapped normal are the body's own, and so are the roughness and metalness by
	// the time this line runs — the two lines above put them back on `s`, which is
	// where `standard` reads them. `reflectance` stays the material's; no layer has
	// one, because the extension has no field for it. On a stack that changed none
	// of them it is the same arithmetic `c * lambert(n)` was, so nothing already
	// written moves.
	// The occlusion is the fourth argument only when there is one, so every stack
	// written before the base maps existed emits the same two-or-three-argument
	// call it always did. `standard` folds `ao` into the ambient floor and the
	// environment reflection and into nothing else — its header says why.
	const shaded = ao === '1.0' ? 'standard(s, c, n)' : `standard(s, c, n, ${ao})`;
	if (anyEmissive) {
		// The lightmap stores the direct diffuse of the baked lights and
		// nothing else, so the stack's own glow stays out of that variant.
		body.push(`    if (MATERIAL_LIGHTMAP_BAKE) return ${shaded};`);
		body.push(`    return ${shaded} + e;`);
	} else {
		body.push(`    return ${shaded};`);
	}
	body.push('}');

	stats.samplers = Object.keys(textures).length;
	return { fragment: body.join('\n'), textures, uniforms, stats };
}

// What a stack gives up, in order, when it wants more samplers than a material
// may declare — and the reason it gives something up at all.
//
// **Refusing the whole surface because of one map is the wrong trade.** A stack
// that will not build leaves its mesh drawing the plain base material, which for
// a terrain is one flat colour where the file describes three; losing a
// millimetre of parallax off a gravel layer is not a comparable loss. So the
// budget is spent on the maps that change the picture most and the rest are shed
// with a warning naming them, rather than the whole stack being thrown away with
// a warning naming a number.
//
// The order, cheapest thing to lose first:
//
//  1. **Every layer's height.** Parallax is a uv shift of a fraction of a texel
//     at most angles and the layer keeps its albedo, its normal and its mask —
//     the relief is the one map whose absence is invisible head-on.
//  2. **Every layer's metallic-roughness.** The layer keeps whatever `roughness`
//     and `metalness` factors it stated, so the surface stays in the right half
//     of the range and only stops varying per texel.
//  3. **The base height.** Last of the three because it moves the uv for the
//     whole stack — the mask included — so dropping it changes where every layer
//     sits rather than how one of them is lit.
//
// Within 1 and 2 the layers shed in stack order, bottom first: the top of the
// stack is what is drawn over everything else and is the relief most likely to be
// seen. Nothing below the base height is shed — a stack still over the budget
// with all three gone is asking for more albedos, normals or masks than a
// material has bindings for, and which of *those* to lose is a decision about
// what the surface is rather than about how it is lit. It is refused instead, and
// that refusal now names what was already shed.
//
// The base's own metallic-roughness, occlusion and emissive maps are not on the
// list either, and do not need to be: they arrived in the same change that took
// the budget from eight to twelve, so a stack that fit in eight has three
// bindings of room for all three of them and cannot be pushed over by carrying
// them.
function shedding(base, layers) {
	const steps = [];
	for (const layer of layers) {
		if (layer.detailTexture === null || layer.detailStrength === 0) continue;
		steps.push({ what: `${layer.label}: detailTexture`, drop: () => { layer.detailTexture = null; } });
	}
	for (const layer of layers) {
		if (layer.height === null || (layer.depth === 0 && layer.heightBlend === 0)) continue;
		steps.push({ what: `${layer.label}: height`, drop: () => { layer.height = null; } });
	}
	for (const layer of layers) {
		if (layer.metallicRoughness === null) continue;
		steps.push({
			what: `${layer.label}: metallicRoughness`,
			drop: () => { layer.metallicRoughness = null; },
		});
	}
	if (base.height !== null && (base.depth !== 0 || layers.some(l => l.heightBlend > 0))) {
		steps.push({ what: 'the base height', drop: () => { base.height = null; } });
	}
	return steps;
}

// A live view of one layer: which images it samples, and its tint and opacity
// when it asked to be animated.
//
// It exists so that the generated sampler names stay an implementation detail.
// `mat.layers[1].map = moss` is the line somebody writes; `mat.textures.layer1_map
// = moss` is the line that does the same thing and requires knowing what this
// file called the binding — and a name this file is free to change.
class LayerView {
	constructor(owner, layer) {
		this._owner = owner;
		this._layer = layer;
		this.name = layer.name;
		this.at = layer.at;
	}

	_sampler(which) {
		const name = this._layer.samplers[which];
		if (name === undefined) {
			throw new TypeError(
				`${this._layer.label} declared no ${which} — a sampler is part of the shader this stack `
				+ 'generated, so add it to the description and build the material again'
			);
		}
		return name;
	}

	get map() { return this._owner.textures[this._sampler('map')]; }
	set map(v) { this._owner.textures[this._sampler('map')] = v; }

	get normal() { return this._owner.textures[this._sampler('normal')]; }
	set normal(v) { this._owner.textures[this._sampler('normal')] = v; }

	get emissive() { return this._owner.textures[this._sampler('emissive')]; }
	set emissive(v) { this._owner.textures[this._sampler('emissive')] = v; }

	get maskTexture() { return this._owner.textures[this._sampler('mask')]; }
	set maskTexture(v) { this._owner.textures[this._sampler('mask')] = v; }

	get height() { return this._owner.textures[this._sampler('height')]; }
	set height(v) { this._owner.textures[this._sampler('height')] = v; }

	get detailTexture() { return this._owner.textures[this._sampler('detail')]; }
	set detailTexture(v) { this._owner.textures[this._sampler('detail')] = v; }

	get metallicRoughness() { return this._owner.textures[this._sampler('metallicRoughness')]; }
	set metallicRoughness(v) { this._owner.textures[this._sampler('metallicRoughness')] = v; }

	// The two that are only there when the layer said `animated: true`.
	//
	// The refusal names the flag rather than saying "no such uniform", because
	// the caller did not misspell anything — they asked for a value that was
	// baked into the shader as a literal, and the fix is one word in the
	// description rather than a different property here.
	_params() {
		const name = this._layer.samplers.params;
		if (name === undefined) {
			throw new TypeError(
				`${this._layer.label} baked its tint and opacity into the shader — say { animated: true } `
				+ 'on it to spend 16 of the material\'s 52 uniform bytes and make them settable'
			);
		}
		return name;
	}

	get tint() { return this._owner.uniforms[this._params()].slice(0, 3); }

	set tint(v) {
		const name = this._params();
		const was = this._owner.uniforms[name];
		if (!Array.isArray(v) || v.length !== 3) {
			throw new TypeError(`${this._layer.label}: tint wants three numbers, like [0.9, 0.95, 1]`);
		}
		this._owner.uniforms[name] = [v[0], v[1], v[2], was[3]];
	}

	get opacity() { return this._owner.uniforms[this._params()][3]; }

	set opacity(v) {
		const name = this._params();
		if (typeof v !== 'number' || !Number.isFinite(v) || v < 0 || v > 1) {
			throw new TypeError(`${this._layer.label}: opacity wants a number from 0 to 1, not ${String(v)}`);
		}
		const was = this._owner.uniforms[name];
		this._owner.uniforms[name] = [was[0], was[1], was[2], v];
	}

	toJSON() {
		return {
			name: this._layer.name,
			blend: this._layer.blend,
			mask: this._layer.channel,
			maskSource: this._layer.vertexMask ? 'vertexColor' : 'texture',
			...(this._layer.maskAttribute ? { maskAttribute: this._layer.maskAttribute } : {}),
			invert: this._layer.invert,
			animated: this._layer.animated,
			// Read back rather than settable, unlike the tint beside them. They are
			// literals in the generated source and there is no `animated` for them:
			// a second float4 per layer would double what the stack spends of the
			// uniform budget for two numbers that describe a material rather than
			// something moving.
			roughness: this._layer.roughness,
			metalness: this._layer.metalness,
			bump: this._layer.height !== null ? { ...this._layer.bump } : null,
			...(this._layer.heightBlend > 0 ? { heightBlend: this._layer.heightBlend } : {}),
			...(this._layer.heightOffset !== 0 ? { heightOffset: this._layer.heightOffset } : {}),
			...(this._layer.detailStrength > 0 ? { detailStrength: this._layer.detailStrength } : {}),
			samplers: { ...this._layer.samplers },
		};
	}
}

// An ordered stack of materials blended over a base one — the renderer's half of
// `CUSTOM_materials_layers`.
//
// The base material stays where core glTF puts it, in `map` and the mesh's own
// base colour factor, so a stack is genuinely *extra*: drop every layer and what
// is left renders as it always did. That is the property the extension is built
// around and it survives intact here, because `s.albedo` is where the stack
// starts.
export class LayeredMaterial extends ShaderMaterial {
	constructor(options) {
		if (options === null || typeof options !== 'object') {
			throw new TypeError(
				'new three.LayeredMaterial({ map, mask, layers }) wants an options object'
			);
		}
		for (const key of Object.keys(options)) {
			// `TOP_KEYS` first, because `roughness` and `metalness` are in both
			// tables: they are the material's to set and not a layer's, and the
			// entry in `UNSUPPORTED` is the sentence a *layer* is refused with.
			if (TOP_KEYS.has(key)) continue;
			if (UNSUPPORTED[key] !== undefined) {
				throw new TypeError(`LayeredMaterial: ${key} is not supported — ${UNSUPPORTED[key]}`);
			}
			{
				throw new TypeError(
					`LayeredMaterial has no option called '${key}' — it takes ${[...TOP_KEYS].join(', ')}`
				);
			}
		}

		const raw = options.layers ?? [];
		if (!Array.isArray(raw)) {
			throw new TypeError('`layers` wants an array of layer descriptions, outermost last');
		}
		const bump = readBump(options.bump, 'LayeredMaterial', true);
		const name = options.name === undefined || options.name === null ? '' : String(options.name);
		const prelude = options.prelude ?? '';
		if (typeof prelude !== 'string') {
			throw new TypeError(
				'`prelude` wants shady statements, like `if (length(s.position.xz) > s.uniforms.radius) discard;`'
			);
		}
		const own = options.uniforms ?? {};
		if (typeof own !== 'object' || Array.isArray(own)) {
			throw new TypeError('`uniforms` wants an object like { radius: 40, centre: [0, 0] }');
		}
		const base = {
			map: checkTexture(options.map, 'LayeredMaterial: map'),
			normal: checkTexture(options.normal, 'LayeredMaterial: normal'),
			mask: checkTexture(options.mask, 'LayeredMaterial: mask'),
			// The base material's own relief, which is where the extension puts it
			// too — under `base`, beside nothing else, because core glTF has no slot
			// for a height map at all. It moves the uv for the whole stack.
			height: checkTexture(options.height, 'LayeredMaterial: height'),
			// The three core-glTF maps a generated pipeline has no built-in slot for.
			// Named the way the material they came off names them — see `TOP_KEYS` —
			// and turned into the stack's own vocabulary here, once, so `emit` reads
			// as a description of the shader.
			metallicRoughness: checkTexture(
				options.metalnessRoughnessMap, 'LayeredMaterial: metalnessRoughnessMap'
			),
			ao: checkTexture(options.aoMap, 'LayeredMaterial: aoMap'),
			emissive: checkTexture(options.emissiveMap, 'LayeredMaterial: emissiveMap'),
			bump,
			depth: bump.strength * bump.distance,
		};

		// Read every layer before rejecting any of them for budget, so that a
		// description with a typo in layer 5 is told about the typo rather than
		// about the total — the typo is the thing they can act on.
		const all = raw.map((layer, at) => readLayer(layer, at));
		// **A disabled layer is dropped here rather than emitted and multiplied by
		// zero**, which is what makes `enabled: false` the way to get back under
		// the sampler budget rather than a flag that costs the same as being on.
		const layers = all.filter(l => l.enabled);

		const animated = layers.filter(l => l.animated);
		if (animated.length > ANIMATED_LIMIT) {
			throw new TypeError(
				`${animated.length} layers asked to be animated and a material has room for ${ANIMATED_LIMIT}: `
				+ `each one spends a float4 of the ${UNIFORM_BUDGET} uniform bytes in the push block. `
				+ `${animated.map(l => l.label).join(', ')} — drop \`animated\` from the ones that do not change.`
			);
		}

		let { fragment, textures, uniforms, stats } = emit(base, layers, prelude);
		const wanted = Object.keys(textures).length;
		const shed = [];
		for (const step of shedding(base, layers)) {
			if (Object.keys(textures).length <= TEXTURE_LIMIT) break;
			step.drop();
			shed.push(step.what);
			({ fragment, textures, uniforms, stats } = emit(base, layers, prelude));
		}
		const count = Object.keys(textures).length;
		if (count > TEXTURE_LIMIT) {
			throw new TypeError(
				`this stack needs ${count} samplers and a material may declare ${TEXTURE_LIMIT}: `
				+ `${layers.length} layers over ${base.mask ? 'a shared mask' : 'no shared mask'}`
				+ `${shed.length === 0 ? '' : `, with ${shed.length} shed already`}. `
				+ 'Pack the masks into the four channels of one texture, drop a layer\'s map or '
				+ 'normal, or turn a layer off with { enabled: false }.'
			);
		}
		// One warning for the whole stack, after it is known to fit, because the
		// caller cannot act on the intermediate attempts and a line per dropped map
		// would bury the one fact that matters — that this surface is drawing with
		// less than the file describes.
		if (shed.length > 0) {
			console.warn(
				`three: ${name === '' ? 'a LayeredMaterial' : `"${name}"`} needed ${wanted} samplers `
				+ `and a material may declare ${TEXTURE_LIMIT} — dropped ${shed.join(', ')}. `
				+ 'The stack still draws; pack its masks into one texture or turn a layer off to keep them.'
			);
		}

		// The caller's uniforms share `s.uniforms` with the generated ones, so a
		// name both use would be one field with two meanings.
		for (const key of Object.keys(own)) {
			if (uniforms[key] === undefined) continue;
			const layer = layers.find(l => l.samplers.params === key);
			throw new TypeError(
				`LayeredMaterial: uniform '${key}' is the one ${layer ? layer.label : 'the stack'} `
				+ 'is animated through — give yours another name'
			);
		}

		super({
			fragment,
			textures,
			uniforms: { ...uniforms, ...own },
			...(options.vertex !== undefined ? { vertex: options.vertex } : {}),
			...(options.bounds !== undefined ? { bounds: options.bounds } : {}),
			side: options.side ?? FrontSide,
			...(options.transparent !== undefined ? { transparent: options.transparent } : {}),
			...(options.blending !== undefined ? { blending: options.blending } : {}),
			...(options.opacity !== undefined ? { opacity: options.opacity } : {}),
			...(options.roughness !== undefined ? { roughness: options.roughness } : {}),
			...(options.metalness !== undefined ? { metalness: options.metalness } : {}),
			...(options.reflectance !== undefined ? { reflectance: options.reflectance } : {}),
			...(options.renderOrder !== undefined ? { renderOrder: options.renderOrder } : {}),
		});

		// The base map goes through the inherited `map` setter rather than through
		// a sampler of its own: it is binding 0, the template samples it into
		// `s.albedo` before the body runs, and a second copy in a declared sampler
		// would be the same image bound twice and multiplied in twice.
		if (base.map !== null) this.map = base.map;

		// A name the way `Object3D` carries one, and the only material in this API
		// that takes one — because it is the only one that can decide, on its own,
		// to draw less than it was asked for. The warning above is what it is for.
		this.name = name;
		// What this stack costs, counted while the source was written: how many
		// samplers it spends, how many parallax solves it does, and how many taps
		// a pixel can ask for. There is no other way to read the price of a stack
		// without disassembling it, and `three.stats()` cannot see a material.
		this.stats = stats;
		this._layers = layers;
		this.layers = layers.map(l => new LayerView(this, l));
		this.prelude = prelude;

		// What `clone()` builds from. The description is copied a layer deep, so a
		// caller editing its own objects later does not change what a clone gets.
		// `_built` and `_generated` are what each sampler and generated uniform
		// started as, so a clone can tell a later swap from the description.
		this._options = { ...options, layers: raw.map(l => ({ ...l })) };
		this._baseBump = base.height !== null ? { ...bump } : null;
		this._own = Object.keys(own);
		this._built = textures;
		this._generated = uniforms;

		// **The stack crosses a second time, as a description.** The first
		// crossing was the shader, and a shader cannot be read back: "this layer
		// multiplies" is a choice of expression by the time `emit` is done, and
		// `scene.export` needs the word to write `CUSTOM_materials_layers`. Until
		// this existed a stack loaded from a .glb exported intact and an identical
		// one written here exported as a flat colour, which is a difference no
		// script could see and none should have had to.
		//
		// Sampler *names* rather than the images behind them: the host resolves
		// them to bindings once and reads whatever is bound at export time, so
		// `mat.layers[1].map = moss` needs no second crossing to stay true.
		// `js/bind_shader.c3` and `ScriptLayer` carry that argument.
		H.beginMaterialLayers(
			this._index(),
			textures.layer_mask !== undefined ? 'layer_mask' : '',
			textures.base_normal_map !== undefined ? 'base_normal_map' : '',
			textures.base_height_map !== undefined ? 'base_height_map' : '',
			base.bump.strength,
			base.bump.distance,
			textures.base_surface_map !== undefined ? 'base_surface_map' : '',
			textures.base_ao_map !== undefined ? 'base_ao_map' : '',
			textures.base_emissive_map !== undefined ? 'base_emissive_map' : '',
		);
		for (const l of layers) {
			H.addMaterialLayer(
				this._index(),
				l.name,
				l.samplers,
				BLEND_BY_ORDINAL.indexOf(l.blend),
				l.vertexMask ? MASK_VERTEX_COLOR : (l.channel !== null ? MASK_TEXTURE : MASK_NONE),
				Math.max(0, CHANNEL_BY_ORDINAL.indexOf(l.channel ?? 'r')),
				l.invert,
				l.opacity,
				l.tint[0], l.tint[1], l.tint[2],
				l.emissiveFactor[0], l.emissiveFactor[1], l.emissiveFactor[2],
				// The extension's own defaults where the layer said nothing, because
				// this is the file's vocabulary rather than the description's: `null`
				// means "stated nothing" here and there is no such value in a glTF.
				// A layer that never mentioned either writes the two numbers a layer
				// that never mentioned either is read back as.
				l.metalness ?? 1,
				l.roughness ?? 1,
				l.bump.strength,
				l.bump.distance,
				l.uvScale[0], l.uvScale[1],
				l.uvOffset[0], l.uvOffset[1],
				l.maskAttribute,
				l.heightBlend,
				l.heightOffset,
				l.detailStrength,
				l.detailUvScale[0], l.detailUvScale[1],
				l.detailUvOffset[0], l.detailUvOffset[1],
			);
		}
	}

	// The base material's relief ({ strength, distance, steps, shadow }), or null
	// when the stack has no base height map. Read-only because `steps` and
	// `shadow` are baked into the generated source; pass a new one to `clone({ bump })`.
	get bump() { return this._baseBump === null ? null : { ...this._baseBump }; }

	// A new LayeredMaterial from this one's options, with `changes` laid over
	// them: `mat.clone({ vertex, uniforms, prelude })` adds a cut to a stack that
	// was imported rather than written.
	//
	// What was set after construction comes along unless `changes` states it:
	// the base map, the surface numbers, the caller's uniforms, the uv transform,
	// the cut-out and the glow, and any image or animated tint swapped into a
	// sampler or uniform the clone still declares with the same starting value.
	//
	// The images are shared, not copied. Each material holds its own reference to
	// them on the host, so disposing either material leaves the other drawing. The
	// clone is built from the same Texture objects, so they must still be alive
	// when it is made.
	clone(changes = {}) {
		if (changes === null || typeof changes !== 'object' || Array.isArray(changes)) {
			throw new TypeError('mat.clone(changes) wants an object of LayeredMaterial options, like { prelude }');
		}
		const live = {
			map: this._map,
			side: this.side,
			opacity: this.opacity,
			roughness: this.roughness,
			metalness: this.metalness,
			reflectance: this.reflectance,
			uniforms: Object.fromEntries(this._own.map(n => [n, this._values[n]])),
		};
		const made = new LayeredMaterial({ ...this._options, ...live, ...changes });

		made.alphaTest = this.alphaTest;
		made.emissiveIntensity = this.emissiveIntensity;
		made.emissive = this.emissive;
		made.repeat = this.repeat;
		made.offset = this.offset;
		const variants = this.uvVariants;
		if (variants.length > 0) made.uvVariants = variants;
		if (this.stochastic) made.stochastic = true;
		if (!this.castShadow) made.castShadow = false;
		if (this.renderOrder !== 0) made.renderOrder = this.renderOrder;

		// A swap made after construction, carried only where the clone's slot
		// started from the same image: a slot `changes` refilled keeps the new one.
		for (const [slot, was] of Object.entries(this._built)) {
			const now = this._textureValues[slot];
			if (now !== was && made._built[slot] === was) made.textures[slot] = now;
		}
		for (const [slot, was] of Object.entries(this._generated)) {
			const start = made._generated[slot];
			if (start !== undefined && start.every((c, i) => c === was[i])) made.uniforms[slot] = this._values[slot];
		}
		return made;
	}

	toJSON() {
		return {
			...super.toJSON(),
			type: 'LayeredMaterial',
			name: this.name,
			// Only when there is one, so a plain stack serialises as it did before.
			...(this.prelude ? { prelude: this.prelude } : {}),
			layers: this.layers.map(l => l.toJSON()),
		};
	}
}
