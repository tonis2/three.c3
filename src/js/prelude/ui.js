// three.c3 — `three.ui`: the interface, described rather than drawn.
//
// Two verbs and a helper. `set(tree)` when the structure changes, `patch(key,
// props)` when a value does, and `draw(ops)` for the screen-space layer that is
// one `draw` node filling the frame. `measure(text)` is what makes drawing text
// by hand possible at all.
//
// ## What this file does before the host sees a tree
//
// It checks every node and says what is wrong in a sentence naming it, resolves
// the aliases (`label` for `text`, `padding` for `insets`, …) and the colour,
// pair and inset spellings, and hands `bind_ui.c3` a fresh object holding only
// what the script said. A typo is a TypeError naming the node, not a panel that
// quietly fails to appear.
//
// ## It is retained, and that is the point
//
// cui caches paint output per element: a tree that did not change costs nothing
// on the next frame. So call `set` when the shape of the interface changed and
// `patch` when one value did — not both, every frame. An immediate-mode API
// would rebuild the same picture sixty times a second to show the same thing.
//
// ## Keys
//
// Give anything you type into, scroll, or open a `key`. A rebuild is what `set`
// does, and a key is how the text under somebody's fingers, the scroll position
// and the open popup survive it — along with the keyboard focus. Anything
// stateless never needs one; `patch` needs one, because a key is the address.

import { readColor } from './math.js';

const H = globalThis.__three;

// The node kinds; `bind_ui.c3` keeps the same list as `UI_KIND_NAMES`.
const KINDS = new Set([
	'column', 'row', 'stack', 'padding', 'grid', 'clip', 'anchored', 'scroll',
	'rect', 'label', 'draw',
	'button', 'checkbox', 'slider', 'select', 'tree', 'textfield',
	'confirmDialog', 'menu', 'fileBrowser', 'dialog',
	'nodeGraph', 'nodeCard', 'portRow', 'contextMenu',
	'tooltip', 'dragFloat',
]);

// The seven Painter primitives and a picture; `UI_OP_NAMES` on the host.
const OP_NAMES = new Set(['rect', 'circle', 'ellipse', 'line', 'arc', 'text', 'shadow', 'image']);

// Every spelling a script may use, to the one the host reads.
const MAIN = {
	start: 'start', center: 'center', centre: 'center', end: 'end',
	between: 'between', 'space-between': 'between', spaceBetween: 'between',
};
const CROSS = { start: 'start', center: 'center', centre: 'center', end: 'end', stretch: 'start' };

const TYPES = [...KINDS].join(', ');
const OPS = [...OP_NAMES].join(', ');

function num(value, where, fallback = 0) {
	if (value === undefined || value === null) return fallback;
	const n = Number(value);
	if (!Number.isFinite(n)) throw new TypeError(`${where} wants a number, got ${JSON.stringify(value)}`);
	return n;
}

// A pair, from whichever of the three spellings a script reached for. `[w, h]`
// is the one this file emits and the only one the host reads.
function pair(value, where, fallback) {
	if (value === undefined || value === null) return fallback;
	if (typeof value === 'number') return [num(value, where), num(value, where)];
	if (Array.isArray(value)) return [num(value[0], where), num(value[1], where)];
	if (typeof value === 'object') {
		if ('x' in value || 'y' in value) return [num(value.x, where), num(value.y, where)];
		if ('width' in value || 'height' in value) return [num(value.width, where), num(value.height, where)];
	}
	throw new TypeError(`${where} wants [x, y], {x, y} or a single number`);
}

// Four numbers, CSS-style: one is every edge, two is {vertical, horizontal} for
// insets and {TL/BR, TR/BL} for radii, four is the lot. The order is the one cui
// uses — insets {left, top, right, bottom}, radii {TL, TR, BR, BL} — and it is
// worth being explicit about because the two are not the same order.
function quad(value, where, order) {
	if (value === undefined || value === null) return undefined;
	if (typeof value === 'number') { const n = num(value, where); return [n, n, n, n]; }
	if (Array.isArray(value)) {
		const v = value.map(n => num(n, where));
		if (v.length === 1) return [v[0], v[0], v[0], v[0]];
		if (v.length === 2) return order === 'insets' ? [v[1], v[0], v[1], v[0]] : [v[0], v[1], v[0], v[1]];
		if (v.length >= 4) return [v[0], v[1], v[2], v[3]];
		throw new TypeError(`${where} wants one, two or four numbers`);
	}
	if (typeof value === 'object') {
		if (order === 'insets') {
			return [num(value.left, where), num(value.top, where), num(value.right, where), num(value.bottom, where)];
		}
		return [num(value.tl, where), num(value.tr, where), num(value.br, where), num(value.bl, where)];
	}
	throw new TypeError(`${where} wants a number, an array of them, or an object naming the edges`);
}

function colour(value, where) {
	if (value === undefined || value === null) return undefined;
	return readColor(value, where);
}

function enumOf(table, value, where) {
	if (value === undefined || value === null) return undefined;
	const key = String(value);
	if (!(key in table)) {
		throw new TypeError(`${where} does not know '${key}' — it is one of ${Object.keys(table).join(', ')}`);
	}
	return table[key];
}

function handler(value, where) {
	if (value === undefined || value === null) return undefined;
	if (typeof value !== 'function') throw new TypeError(`${where} wants a function`);
	if (value.constructor && value.constructor.name === 'AsyncFunction') {
		throw new TypeError(
			`${where} must be synchronous — an async handler returns before it has done anything, `
			+ 'and the frame does not wait. Do the awaiting in a run_script.'
		);
	}
	return value;
}

// Assign only what was actually given. The host tells "leave this alone" from
// "set this to zero" by whether the property is there at all, and that is what
// makes a keyed textfield keep what somebody typed and a keyed slider keep where
// the drag left it.
function put(out, name, value) {
	if (value !== undefined) out[name] = value;
}

// -----------------------------------------------------------------------
// Drawing

function normaliseOp(op, at) {
	if (op === null || typeof op !== 'object') {
		throw new TypeError(`three.ui op ${at} is not an object — each one is { op: '...', ... }`);
	}
	const name = String(op.op ?? op.type ?? '');
	if (!OP_NAMES.has(name)) {
		throw new TypeError(`three.ui op ${at} has no such op '${name}' — it is one of ${OPS}`);
	}
	const where = `three.ui op ${at} (${name})`;
	const out = { op: name };

	put(out, 'color', colour(op.color, `${where} color`));
	put(out, 'borderColor', colour(op.borderColor, `${where} borderColor`));
	put(out, 'borderWidth', op.borderWidth === undefined ? undefined : num(op.borderWidth, `${where} borderWidth`));
	put(out, 'corners', quad(op.radius ?? op.borderRadius, `${where} radius`, 'radii'));
	put(out, 'font', op.font === undefined ? undefined : num(op.font, `${where} font`));

	switch (name) {
		case 'rect':
			out.at = pair(op.at ?? op.pos, `${where} at`, [0, 0]);
			out.to = pair(op.size, `${where} size`, [0, 0]);
			break;
		case 'circle':
			out.at = pair(op.center ?? op.centre ?? op.at, `${where} center`, [0, 0]);
			out.radius = num(op.radius, `${where} radius`);
			// A circle's `radius` is its size, so it cannot double as the corner
			// rounding the shared reader above took it for.
			delete out.corners;
			break;
		case 'ellipse':
			out.at = pair(op.center ?? op.centre ?? op.at, `${where} center`, [0, 0]);
			out.to = pair(op.radii ?? op.size, `${where} radii`, [0, 0]);
			delete out.corners;
			break;
		case 'line':
			out.at = pair(op.from ?? op.at, `${where} from`, [0, 0]);
			out.to = pair(op.to, `${where} to`, [0, 0]);
			out.thickness = num(op.thickness ?? 1, `${where} thickness`);
			break;
		case 'arc':
			out.at = pair(op.center ?? op.centre ?? op.at, `${where} center`, [0, 0]);
			out.radius = num(op.radius, `${where} radius`);
			out.start = num(op.start, `${where} start`);
			out.sweep = num(op.sweep, `${where} sweep`);
			out.thickness = num(op.thickness ?? 1, `${where} thickness`);
			delete out.corners;
			break;
		case 'text':
			out.at = pair(op.at ?? op.pos, `${where} at`, [0, 0]);
			out.text = String(op.text ?? '');
			out.size = num(op.size, `${where} size`);
			delete out.corners;
			break;
		case 'shadow':
			out.at = pair(op.at ?? op.pos, `${where} at`, [0, 0]);
			out.to = pair(op.size, `${where} size`, [0, 0]);
			out.blur = num(op.blur, `${where} blur`);
			break;
		case 'image':
			// { op: 'image', at, size, texture, uv? } — `texture` is what
			// `three.ui.texture` answered. The picture fills the box, so a
			// caller keeps the aspect by choosing the size.
			out.at = pair(op.at ?? op.pos, `${where} at`, [0, 0]);
			out.to = pair(op.size, `${where} size`, [0, 0]);
			out.texture = num(op.texture, `${where} texture`);
			if (op.uv !== undefined && op.uv !== null) {
				if (!Array.isArray(op.uv) || op.uv.length !== 4) {
					throw new TypeError(`${where} uv wants [u0, v0, u1, v1]`);
				}
				out.uv = op.uv.map((v) => num(v, `${where} uv`));
			}
			delete out.color;
			break;
	}
	return out;
}

function normaliseOps(ops, where) {
	if (ops === undefined || ops === null) return undefined;
	if (!Array.isArray(ops)) throw new TypeError(`${where} wants an array of ops`);
	return ops.map((op, i) => normaliseOp(op, `${i} of ${where}`));
}

// -----------------------------------------------------------------------
// A node editor

const SELECT_MODE = ['replace', 'add', 'toggle'];
const GRAPH_TARGET = ['background', 'node', 'port', 'wire', 'group'];
const GRAPH_COMMAND = ['delete', 'copy', 'cut', 'paste', 'duplicate', 'selectAll', 'undo', 'redo'];

// The graph's three lists, by index: wires and cards name nodes and ports by
// their position here. Flags are bits, the order `UiGraphNode` reads.
function normaliseGraphNodes(nodes, where) {
	if (nodes === undefined || nodes === null) return [];
	if (!Array.isArray(nodes)) throw new TypeError(`${where} wants an array of nodes`);
	return nodes.map((n, i) => {
		const at = `${where}[${i}]`;
		if (n === null || typeof n !== 'object') throw new TypeError(`${at} is { pos, title, ... }`);
		const out = {
			pos: pair(n.pos ?? n.at, `${at} pos`, [0, 0]),
			title: String(n.title ?? ''),
			flags: (n.selected ? 1 : 0) | (n.error ? 2 : 0) | (n.running ? 4 : 0) | (n.muted ? 8 : 0) | (n.collapsed ? 16 : 0),
		};
		put(out, 'width', n.width === undefined ? undefined : num(n.width, `${at} width`));
		if (n.tag !== undefined && n.tag !== null) out.tag = String(n.tag);
		put(out, 'header', colour(n.header, `${at} header`));
		put(out, 'progress', n.progress === undefined ? undefined : num(n.progress, `${at} progress`));
		return out;
	});
}

function normaliseGraphPorts(ports, where) {
	if (ports === undefined || ports === null) return [];
	if (!Array.isArray(ports)) throw new TypeError(`${where} wants an array of ports`);
	return ports.map((p, i) => {
		const at = `${where}[${i}]`;
		if (p === null || typeof p !== 'object') throw new TypeError(`${at} is { node, output, label, color }`);
		const out = { node: num(p.node, `${at} node`), output: !!p.output, label: String(p.label ?? '') };
		put(out, 'color', colour(p.color, `${at} color`));
		if (p.square || p.shape === 'square') out.square = true;
		if (p.hollow) out.hollow = true;
		return out;
	});
}

function normaliseGraphWires(wires, where) {
	if (wires === undefined || wires === null) return [];
	if (!Array.isArray(wires)) throw new TypeError(`${where} wants an array of wires`);
	return wires.map((w, i) => {
		const at = `${where}[${i}]`;
		if (w === null || typeof w !== 'object') throw new TypeError(`${at} is { from, to }`);
		const out = { from: num(w.from, `${at} from`), to: num(w.to, `${at} to`) };
		put(out, 'color', colour(w.color, `${at} color`));
		if (w.selected) out.selected = true;
		return out;
	});
}

function normaliseGraphGroups(groups, where) {
	if (groups === undefined || groups === null) return [];
	if (!Array.isArray(groups)) throw new TypeError(`${where} wants an array of groups`);
	return groups.map((g, i) => {
		const at = `${where}[${i}]`;
		if (g === null || typeof g !== 'object') throw new TypeError(`${at} is { pos, size, title, ... }`);
		const out = {
			pos: pair(g.pos ?? g.at, `${at} pos`, [0, 0]),
			size: pair(g.size, `${at} size`, [200, 140]),
			title: String(g.title ?? ''),
		};
		put(out, 'color', colour(g.color, `${at} color`));
		if (g.selected) out.selected = true;
		return out;
	});
}

function normaliseEntries(items, where) {
	if (items === undefined || items === null) return [];
	if (!Array.isArray(items)) throw new TypeError(`${where} wants an array of items`);
	return items.map((item, i) => {
		if (typeof item === 'string') return { label: item };
		if (item === null || typeof item !== 'object') {
			throw new TypeError(`${where}[${i}] is a string or { label, category, hint, disabled }`);
		}
		const out = { label: String(item.label ?? '') };
		if (item.category) out.category = String(item.category);
		if (item.hint) out.hint = String(item.hint);
		if (item.disabled) out.disabled = true;
		return out;
	});
}

// A view as `pan` and `zoom`, from `{ pan: [x, y], zoom }` or `{ x, y, zoom }`.
function readView(view, where, out) {
	if (view === undefined || view === null) return;
	if (typeof view !== 'object') throw new TypeError(`${where} wants { pan: [x, y], zoom }`);
	out.pan = pair(view.pan ?? [view.x ?? 0, view.y ?? 0], `${where} pan`, [0, 0]);
	out.zoom = num(view.zoom ?? 1, `${where} zoom`);
}

// The graph reports through ONE host handler; this turns each event back into
// the named callback a script attached, with the arguments that callback is
// documented to take. Built per node, from whichever handlers it has.
function graphDispatcher(node, where) {
	const fns = {};
	for (const name of ['onSelect', 'onBox', 'onMove', 'onConnect', 'onDisconnect', 'onWireSelect',
		'onWireDropped', 'onContext', 'onCommand', 'onAddRequest', 'onView', 'onCollapse', 'onGroupMove', 'onGroupSelect']) {
		const fn = handler(node[name], `${where} ${name}`);
		if (fn !== undefined) fns[name] = fn;
	}
	if (Object.keys(fns).length === 0) return undefined;
	return (e) => {
		const plane = [e.x, e.y];
		const screen = [e.sx, e.sy];
		switch (e.type) {
			case 'select': return fns.onSelect?.(e.target, SELECT_MODE[e.item]);
			case 'box': return fns.onBox?.(e.list ?? [], SELECT_MODE[e.item]);
			case 'move': return fns.onMove?.(e.x, e.y, e.done);
			case 'connect': return fns.onConnect?.(e.index, e.item);
			case 'disconnect': return fns.onDisconnect?.(e.index);
			case 'wireSelect': return fns.onWireSelect?.(e.index, SELECT_MODE[e.item]);
			case 'wireDropped': return fns.onWireDropped?.(e.index, plane, screen);
			case 'context': return fns.onContext?.(GRAPH_TARGET[e.index], e.target, plane, screen);
			case 'command': return fns.onCommand?.(GRAPH_COMMAND[e.index]);
			case 'add': return fns.onAddRequest?.(plane, screen);
			case 'view': return fns.onView?.(plane, e.value);
			case 'collapse': return fns.onCollapse?.(e.target);
			case 'groupMove': return fns.onGroupMove?.(e.index, e.x, e.y, e.item !== 0, e.done);
			case 'groupSelect': return fns.onGroupSelect?.(e.index, SELECT_MODE[e.item]);
		}
		return undefined;
	};
}

// -----------------------------------------------------------------------
// Nodes

function normalise(node, path) {
	if (node === null || node === undefined) return null;
	if (typeof node !== 'object') {
		throw new TypeError(`three.ui: ${path} is not a node — every node is an object with a type`);
	}

	const type = String(node.type ?? '');
	if (!KINDS.has(type)) {
		throw new TypeError(`three.ui: ${path} has no such type '${type}' — it is one of ${TYPES}`);
	}
	const where = `three.ui ${path} (${type})`;
	const out = { type };

	if (node.key !== undefined && node.key !== null) out.key = String(node.key);

	// Layout, shared by everything that has it. A field a kind does not use is
	// simply not read on the far side, which is why one reader serves all
	// twenty-one and there is no per-type table of allowed properties to keep in
	// step with cui. A `dialog` is the one that reads them for its BODY rather
	// than for itself: the panel is chrome cui sizes, and `gap`, `size` and the
	// alignments are the only reading of them on that kind that means anything.
	put(out, 'gap', node.gap === undefined ? undefined : num(node.gap, `${where} gap`));
	put(out, 'gapY', node.gapY === undefined ? undefined : num(node.gapY, `${where} gapY`));
	put(out, 'main', enumOf(MAIN, node.main ?? node.mainAlign, `${where} main`));
	put(out, 'cross', enumOf(CROSS, node.cross ?? node.crossAlign, `${where} cross`));
	put(out, 'insets', quad(node.insets ?? node.padding, `${where} insets`, 'insets'));
	put(out, 'radii', quad(node.radius ?? node.radii, `${where} radius`, 'radii'));
	put(out, 'margin', node.margin === undefined ? undefined : pair(node.margin, `${where} margin`, [0, 0]));
	put(out, 'cell', node.cell === undefined ? undefined : pair(node.cell, `${where} cell`, [0, 0]));
	put(out, 'h', enumOf(CROSS, node.h ?? node.horizontal, `${where} h`));
	put(out, 'v', enumOf(CROSS, node.v ?? node.vertical, `${where} v`));
	if (node.solid) out.solid = true;
	// A `stack` that sizes to its last child instead of filling — see `UiWrap`
	// in `render/ui.c3`. It is what a card with a background is made of, and it
	// is the difference between saying how tall the card is and letting what is
	// in it decide.
	if (node.wrap) out.wrap = true;

	// `size` is per axis and zero means "take what you are offered", which is
	// cui's own convention and the reason a panel with no size fills its parent.
	const size = node.size !== undefined ? pair(node.size, `${where} size`, [0, 0])
		: (node.width !== undefined || node.height !== undefined)
			? [num(node.width, `${where} width`), num(node.height, `${where} height`)]
			: undefined;
	put(out, 'size', size);

	put(out, 'color', colour(node.color, `${where} color`));
	put(out, 'borderColor', colour(node.borderColor, `${where} borderColor`));
	put(out, 'borderWidth', node.borderWidth === undefined ? undefined : num(node.borderWidth, `${where} borderWidth`));
	put(out, 'accent', colour(node.accent ?? node.checkedColor ?? node.fillColor, `${where} accent`));
	put(out, 'hoverColor', colour(node.hoverColor, `${where} hoverColor`));
	put(out, 'pressColor', colour(node.pressColor, `${where} pressColor`));
	put(out, 'textColor', colour(node.textColor, `${where} textColor`));
	put(out, 'font', node.font === undefined ? undefined : num(node.font, `${where} font`));
	put(out, 'textSize', node.textSize === undefined ? undefined : num(node.textSize, `${where} textSize`));

	// The caption, which every widget that has one spells differently in prose
	// and identically here. A textfield is the exception and is handled below:
	// its `text` is a value somebody typed, not a label.
	// `fileBrowser` is the second exception for the first one's reason: its
	// `text` is where the listing opens, not something written on it.
	if (type !== 'textfield' && type !== 'fileBrowser') {
		const caption = node.text ?? node.label;
		if (caption !== undefined && caption !== null) out.text = String(caption);
		else if (type === 'label') out.text = '';
	}

	switch (type) {
		case 'slider':
			if (node.suffix !== undefined) out.suffix = String(node.suffix);
			if (node.value !== undefined) out.value = num(node.value, `${where} value`);
			put(out, 'min', node.min === undefined ? undefined : num(node.min, `${where} min`));
			put(out, 'max', node.max === undefined ? undefined : num(node.max, `${where} max`));
			put(out, 'step', node.step === undefined ? undefined : num(node.step, `${where} step`));
			put(out, 'curve', node.curve === undefined ? undefined : num(node.curve, `${where} curve`));
			put(out, 'decimals', node.decimals === undefined ? undefined : num(node.decimals, `${where} decimals`));
			if (node.disabled) out.disabled = true;
			break;
		case 'dragFloat':
			if (node.suffix !== undefined) out.suffix = String(node.suffix);
			if (node.value !== undefined) out.value = num(node.value, `${where} value`);
			put(out, 'min', node.min === undefined ? undefined : num(node.min, `${where} min`));
			put(out, 'max', node.max === undefined ? undefined : num(node.max, `${where} max`));
			put(out, 'speed', node.speed === undefined ? undefined : num(node.speed, `${where} speed`));
			put(out, 'step', node.step === undefined ? undefined : num(node.step, `${where} step`));
			put(out, 'decimals', node.decimals === undefined ? undefined : num(node.decimals, `${where} decimals`));
			if (node.disabled) out.disabled = true;
			break;
		case 'tooltip':
			if (node.hint !== undefined) out.suffix = String(node.hint);
			break;
		case 'checkbox':
			if (node.checked !== undefined) out.checked = !!node.checked;
			break;
		case 'select':
			out.options = (node.options ?? []).map(String);
			if (node.selected !== undefined) out.selected = num(node.selected, `${where} selected`);
			break;
		case 'tree':
			out.rows = normaliseRows(node.rows, `${where} rows`);
			if (node.selected !== undefined) out.selected = num(node.selected, `${where} selected`);
			if (node.style !== undefined) out.style = normaliseTreeStyle(node.style, `${where} style`);
			break;
		case 'textfield':
			if (node.text !== undefined && node.text !== null) out.text = String(node.text);
			// Paragraphs: wraps, Return is a newline (ctrl+Return submits), and
			// `size[1]` is the box's height.
			if (node.multiline) out.multiline = true;
			if (node.placeholder !== undefined) out.suffix = String(node.placeholder);
			break;
		case 'scroll':
			if (node.offset !== undefined) out.offset = num(node.offset, `${where} offset`);
			put(out, 'step', node.step === undefined ? undefined : num(node.step, `${where} step`));
			put(out, 'accent', colour(node.thumbColor, `${where} thumbColor`));
			break;
		case 'draw':
			out.ops = normaliseOps(node.ops, `${where} ops`) ?? [];
			break;
		case 'confirmDialog':
			// The question is `text`, which the caption block above has already
			// read — `message` is the spelling that reads best at the call site
			// and wins where both are given.
			if (node.message !== undefined && node.message !== null) out.text = String(node.message);
			out.title = String(node.title ?? '');
			if (node.confirm !== undefined) out.confirm = String(node.confirm);
			if (node.decline !== undefined) out.decline = String(node.decline);
			// `open` rides on `checked` because it is the same kind of field: one
			// the user can change under you, so a snapshot that does not name it
			// leaves the answer nobody has given yet on the screen.
			if (node.open !== undefined) out.checked = !!node.open;
			break;
		case 'menu':
			out.menus = normaliseMenus(node.menus, `${where} menus`);
			break;
		case 'fileBrowser':
			out.text = String(node.start ?? node.path ?? '');
			// The mask rides on `options` for the reason a Select's do: it is a
			// borrowed array of strings and the host fills it with one verb.
			out.options = (node.mask ?? []).map(String);
			break;
		case 'nodeGraph':
			// A node editor. The data is three lists by index — see
			// `normaliseGraphNodes` — and the children are `nodeCard`s naming a
			// node each. Its handlers are fanned out of one host handler, so the
			// generic readers below must not also bind the ones that share a
			// name with another kind's (`onSelect`).
			out.nodes = normaliseGraphNodes(node.nodes, `${where} nodes`);
			out.ports = normaliseGraphPorts(node.ports, `${where} ports`);
			out.wires = normaliseGraphWires(node.wires, `${where} wires`);
			out.groups = normaliseGraphGroups(node.groups, `${where} groups`);
			readView(node.view, `${where} view`, out);
			put(out, 'onGraph', graphDispatcher(node, where));
			put(out, 'canConnect', handler(node.canConnect, `${where} canConnect`));
			if (node.onView) out.graphView = true;
			if (node.onCollapse) out.graphCollapse = true;
			if (node.onGroupMove) out.graphGroupMove = true;
			if (node.onGroupSelect) out.graphGroupSelect = true;
			if (node.dots) out.dots = true;
			// Its colours; `accent` (the selection) and `textColor` are read by
			// the shared block above.
			put(out, 'planeColor', colour(node.planeColor, `${where} planeColor`));
			put(out, 'gridColor', colour(node.gridColor, `${where} gridColor`));
			put(out, 'cardColor', colour(node.cardColor, `${where} cardColor`));
			put(out, 'headerColor', colour(node.headerColor, `${where} headerColor`));
			put(out, 'cardBorder', colour(node.cardBorder, `${where} cardBorder`));
			return finishGraph(out, node, path, where);
		case 'nodeCard':
			out.selected = num(node.node, `${where} node`);
			break;
		case 'portRow':
			out.selected = num(node.port, `${where} port`);
			break;
		case 'contextMenu':
			// Opened at a point on screen: `open` rides on `checked` and `at` on
			// `margin`, the fields a dialog and an anchor already spend.
			out.items = normaliseEntries(node.items, `${where} items`);
			if (node.open !== undefined) out.checked = !!node.open;
			put(out, 'margin', node.at === undefined ? undefined : pair(node.at, `${where} at`, [0, 0]));
			if (node.searchable) out.searchable = true;
			if (node.placeholder !== undefined) out.suffix = String(node.placeholder);
			out.size = [num(node.width ?? 0, `${where} width`), num(node.maxHeight ?? 0, `${where} maxHeight`)];
			break;
		case 'dialog':
			// A floating titled panel, and the ONE kind here whose children are
			// its own subtree rather than a list the host copies: they are built
			// as an element the host keeps and cui borrows, so closing the panel
			// puts it away instead of throwing it out. Everything inside — the
			// text in a field, the offset of a list — is still there on the next
			// open.
			out.title = String(node.title ?? node.text ?? node.label ?? '');
			// `open` rides on `checked` for the same reason a confirmation's
			// does: it is a value the user can change under you, and a snapshot
			// that does not name it leaves the panel where they left it.
			if (node.open !== undefined) out.checked = !!node.open;
			// A modal covers, dims and blocks; `closeOutside` makes a press on
			// that dim the dismissal, and `scrim` is the colour of it.
			//
			// **Put a dialog in a `stack`, beside whatever it floats over.** cui
			// places the panel against where the node was last drawn, so a node
			// its parent moves — the second child of a `column`, say — puts its
			// panel exactly that far wrong and never corrects it. A stack's
			// children all sit at the same origin. A modal wants the same thing
			// for a second reason: it fills what it is offered, so in a column it
			// would take a row of the column's whole height.
			if (node.modal) out.modal = true;
			if (node.closeOutside) out.closeOutside = true;
			// The dim itself. It rides on `pressColor` because a dialog has no
			// pressed state to spend that field on, and `scrim` is what the
			// colour is called at the call site.
			put(out, 'pressColor', colour(node.scrim, `${where} scrim`));
			break;
	}

	put(out, 'onClick', handler(node.onClick, `${where} onClick`));
	put(out, 'onChange', handler(node.onChange, `${where} onChange`));
	put(out, 'onCommit', handler(node.onCommit, `${where} onCommit`));
	put(out, 'onSubmit', handler(node.onSubmit, `${where} onSubmit`));
	put(out, 'onSelect', handler(node.onSelect, `${where} onSelect`));
	put(out, 'onToggle', handler(node.onToggle, `${where} onToggle`));
	// A tree's eye column and its right-press.
	put(out, 'onRowToggle', handler(node.onRowToggle, `${where} onRowToggle`));
	put(out, 'onRowContext', handler(node.onRowContext, `${where} onRowContext`));
	put(out, 'onHover', handler(node.onHover, `${where} onHover`));
	put(out, 'onConfirm', handler(node.onConfirm, `${where} onConfirm`));
	put(out, 'onDismiss', handler(node.onDismiss, `${where} onDismiss`));
	put(out, 'onChoose', handler(node.onChoose, `${where} onChoose`));
	// The pointer, on a `draw` node and nowhere else — every other kind is a
	// widget cui hit-tests for you, and one that wanted raw coordinates would be
	// asking to reimplement the widget it is standing on.
	put(out, 'onPointer', handler(node.onPointer, `${where} onPointer`));
	return finishChildren(out, node, path, type, where);
}

// A graph's children, without the generic handler reading above.
function finishGraph(out, node, path, where) {
	return finishChildren(out, node, path, 'nodeGraph', where);
}

function finishChildren(out, node, path, type, where) {
	// `child` and `children` are the same thing said two ways, because a Padding
	// with one child reads badly as an array of one and a Column with six reads
	// badly as six nested properties.
	const kids = node.children !== undefined ? node.children : (node.child !== undefined ? [node.child] : null);
	if (kids !== null && kids !== undefined) {
		if (!Array.isArray(kids)) throw new TypeError(`${where} children wants an array of nodes`);
		const built = [];
		kids.forEach((kid, i) => {
			// A falsy child is how a script writes a conditional row, so it is
			// skipped rather than refused: `cond && { type: 'label', ... }`.
			if (kid === null || kid === undefined || kid === false) return;
			built.push(normalise(kid, `${path}.children[${i}]`));
		});
		out.children = built;
	}

	// cui's Scroll asserts that it has exactly one child, and a script writing
	// an empty one — a list that has not loaded yet — is not a mistake worth
	// stopping the process over. It gets an empty stack to scroll instead.
	if (type === 'scroll' && (out.children === undefined || out.children.length === 0)) out.children = [{ type: 'stack' }];

	return out;
}

// A menu bar's two levels. A string is a title-less entry's label and `'-'` or
// `null` is a divider, because that is how a menu is written down when nobody is
// making you name the fields.
//
// `MenuQuery` — cui's poll-at-open callback for an item's checked and disabled
// state — deliberately has no spelling here. It exists so a check mark set by a
// keyboard shortcut is right without anyone pushing an update into the menu
// data, and a widget IS somebody pushing: it re-renders from its own state and
// the snapshot carries the answer.
function normaliseMenus(menus, where) {
	if (menus === undefined || menus === null) return [];
	if (!Array.isArray(menus)) throw new TypeError(`${where} wants an array of menus`);
	return menus.map((menu, i) => {
		if (menu === null || typeof menu !== 'object') {
			throw new TypeError(`${where}[${i}] is { title, items: [...] }`);
		}
		return {
			title: String(menu.title ?? menu.label ?? ''),
			items: normaliseMenuItems(menu.items, `${where}[${i}] items`),
		};
	});
}

function normaliseMenuItems(items, where) {
	if (items === undefined || items === null) return [];
	if (!Array.isArray(items)) throw new TypeError(`${where} wants an array of items`);
	return items.map((item, i) => {
		if (item === null || item === undefined || item === '-') return { separator: true };
		if (typeof item === 'string') return { label: item };
		if (typeof item !== 'object') {
			throw new TypeError(`${where}[${i}] is a string, '-', or { label, shortcut, checked, disabled }`);
		}
		return {
			label: String(item.label ?? ''),
			shortcut: item.shortcut === undefined ? '' : String(item.shortcut),
			checked: !!item.checked,
			disabled: !!item.disabled,
			separator: !!item.separator,
		};
	});
}

// The icons a tree row can name, by position in the host's table. The first
// eight are the ones the host seeds (`UiLayer.register_tree_icons`, in this
// order); `three.ui.icon` appends more, and a row may also give a number.
const ICON_IDS = new Map([
	['scene', 1], ['model', 2], ['mesh', 3], ['skeleton', 4],
	['light', 5], ['camera', 6], ['eye', 7], ['eye_shut', 8],
]);

function iconId(value, where) {
	if (value === undefined || value === null || value === false) return 0;
	if (typeof value === 'number') return num(value, where);
	const id = ICON_IDS.get(String(value));
	if (id === undefined) {
		throw new TypeError(
			`${where} names no icon '${String(value)}' — it has ${[...ICON_IDS.keys()].join(', ')}, and three.ui.icon adds more`);
	}
	return id;
}

function normaliseRows(rows, where) {
	if (rows === undefined || rows === null) return [];
	if (!Array.isArray(rows)) throw new TypeError(`${where} wants an array of rows`);
	return rows.map((row, i) => {
		if (typeof row === 'string') return { label: row, depth: 0 };
		if (row === null || typeof row !== 'object') {
			throw new TypeError(`${where}[${i}] is a string or { label, trailing, depth, expandable, expanded, icon, highlighted, toggles }`);
		}
		const out = {
			label: String(row.label ?? ''),
			trailing: row.trailing === undefined ? '' : String(row.trailing),
			depth: num(row.depth, `${where}[${i}] depth`),
			expandable: !!row.expandable,
			expanded: !!row.expanded,
		};
		if (row.icon !== undefined) out.icon = iconId(row.icon, `${where}[${i}] icon`);
		if (row.highlighted) out.highlighted = true;
		if (row.toggles !== undefined && row.toggles !== null) {
			// Column 0 is the outermost; a hole (null) leaves its space empty so the
			// columns of different rows line up.
			out.toggles = row.toggles.slice(0, 2).map((t, c) => (t === null || t === undefined ? null : {
				icon: iconId(t.icon, `${where}[${i}] toggles[${c}] icon`),
				on: t.on === undefined ? true : !!t.on,
			}));
		}
		return out;
	});
}

// A tree's `style`: sizes in points and colours as the rest of the API takes
// them. Only what is named is sent, and a zero means the widget's own default.
function normaliseTreeStyle(style, where) {
	if (style === undefined || style === null) return undefined;
	const out = {};
	for (const name of ['rowHeight', 'indent', 'iconSize', 'toggleWidth', 'padding']) {
		if (style[name] !== undefined) out[name] = num(style[name], `${where} ${name}`);
	}
	for (const name of ['guide', 'alternate', 'highlight', 'trailing', 'mark', 'selectedText']) {
		if (style[name] !== undefined) out[name] = colour(style[name], `${where} ${name}`);
	}
	return out;
}

// -----------------------------------------------------------------------
// `patch`'s fields, checked and in the shape the host reads — shared with
// `UiPanel.patch`, which writes into a panel's interface the same way.
// `verb` is what the script called, for the sentence that refuses a field.
export function patchFields(key, props, verb) {
	if (key === null || key === undefined) throw new TypeError(`${verb}.patch(key, props) wants a key`);
	if (props === null || typeof props !== 'object') {
		throw new TypeError(`${verb}.patch(key, props) wants an object of fields to write`);
	}
	const out = {};
	const where = `${verb}.patch('${key}')`;
	if ('text' in props) out.text = String(props.text);
	if ('value' in props) out.value = num(props.value, `${where} value`);
	if ('checked' in props) out.checked = !!props.checked;
	// A confirmDialog or a dialog going up and coming down is a patch and not
	// a rebuild: a `set` would build a second panel, and the answer somebody
	// is halfway through giving — or the form they are halfway through
	// filling in — would belong to the one just thrown away.
	if ('open' in props) out.checked = !!props.open;
	if ('selected' in props) out.selected = num(props.selected, `${where} selected`);
	if ('offset' in props) out.offset = num(props.offset, `${where} offset`);
	if ('disabled' in props) out.disabled = !!props.disabled;
	if ('color' in props) out.color = colour(props.color, `${where} color`);
	if ('min' in props) out.min = num(props.min, `${where} min`);
	if ('max' in props) out.max = num(props.max, `${where} max`);
	if ('size' in props) out.size = pair(props.size, `${where} size`, [0, 0]);
	if ('ops' in props) out.ops = normaliseOps(props.ops, `${where} ops`);
	if ('options' in props) out.options = (props.options ?? []).map(String);
	if ('rows' in props) out.rows = normaliseRows(props.rows, `${where} rows`);
	if ('menus' in props) out.menus = normaliseMenus(props.menus, `${where} menus`);
	// A node graph's data and view, and where a context menu opens.
	if ('nodes' in props) out.nodes = normaliseGraphNodes(props.nodes, `${where} nodes`);
	if ('ports' in props) out.ports = normaliseGraphPorts(props.ports, `${where} ports`);
	if ('wires' in props) out.wires = normaliseGraphWires(props.wires, `${where} wires`);
	if ('groups' in props) out.groups = normaliseGraphGroups(props.groups, `${where} groups`);
	if ('view' in props) readView(props.view, `${where} view`, out);
	if ('items' in props) out.items = normaliseEntries(props.items, `${where} items`);
	if ('at' in props) out.at = pair(props.at, `${where} at`, [0, 0]);
	return out;
}

// A whole snapshot, checked and in the shape the host reads — `set`'s half,
// shared with `UiPanel.set`.
export function normaliseTree(tree) { return normalise(tree, 'root'); }

// The raw verbs

// The two below without the guard, for `widget.js` — which IS the class layer
// and therefore the one caller allowed to write while widgets are mounted.
export function setTree(tree) { H.uiSet(normalise(tree, 'root')); }
export function clearTree() { H.uiClear(); }

// What `widget.js` fills in on load. Behind an object rather than an import so
// the dependency runs one way: the class layer knows about this file, and this
// file never has to know about it.
export const composed = {
	count: () => 0,
	flush: () => {},
	clear: () => 0,
};

// One interface, two doors, and the last one through would win every frame. A
// script that has mounted a widget describes everything in a `render()`; one
// that has not calls `set` and `draw`. Refused rather than allowed to fight,
// for the reason a patch to a key nothing carries is refused: the alternative
// is a panel that flickers between two descriptions and nothing that says so.
function alone(verb) {
	const n = composed.count();
	if (n === 0) return;
	throw new Error(
		`three.ui.${verb}() cannot run while ${n} widget${n === 1 ? ' is' : 's are'} mounted — `
		+ 'the class layer owns the interface and would overwrite this on the next frame. '
		+ `Put it in a widget's render(), or take the widgets down with three.Widget.unmountAll().`
	);
}

// -----------------------------------------------------------------------
// The namespace

export const ui = {
	// The whole interface, as one description. Call it when the SHAPE changed —
	// a panel opened, a list gained a row, a mode switched. Call `patch` when a
	// number changed.
	//
	//   three.ui.set({
	//     type: 'anchored', h: 'start', v: 'start', margin: 16,
	//     child: { type: 'column', gap: 8, children: [
	//       { key: 'fps', type: 'label', text: '60 fps', color: 0xffffff },
	//       { type: 'button', text: 'Reset', onClick: () => reset() },
	//     ]},
	//   });
	//
	// `null` takes it down. Everything a widget owns — the text in a field, the
	// scroll offset, the open popup, the keyboard focus — survives this call for
	// any node that carried a `key` and is still the same type.
	set(tree) {
		alone('set');
		if (tree === null || tree === undefined) { H.uiClear(); return; }
		H.uiSet(normalise(tree, 'root'));
	},

	// The screen-space layer: a list of drawings positioned in frame pixels,
	// which is what a crosshair, a health bar, a damage flash and a minimap all
	// are. The same seven primitives every built-in widget paints with.
	//
	//   three.ui.draw([
	//     { op: 'arc', center: [110, 110], radius: 90, start: -1.57,
	//       sweep: hp * 6.28, thickness: 10, color: [0.2, 0.9, 0.4, 1] },
	//     { op: 'text', at: [92, 100], text: `${(hp * 100) | 0}%`, size: 18,
	//       color: 0xffffff },
	//   ]);
	//
	// It IS `set` — one `draw` node filling the frame — so it replaces whatever
	// the interface was showing. To put drawings beside widgets, use a `draw`
	// node inside the tree; the coordinates are then the node's own.
	//
	// Coordinates are the same top-left image pixels `three.input.pointer`
	// arrives in, so a reticle at the cursor needs no conversion.
	//
	// A `draw` node INSIDE a tree can take the pointer as well as paint it —
	// `onPointer: e => ...`, called with
	// `{ phase, x, y, buttons, button, wheel, wheelX, shift, ctrl, alt, meta }`.
	// `phase` is 'move', 'down', 'up' or 'wheel'; `x` and `y` are the node's own
	// coordinates; `buttons` is a bitmask (1 left, 2 right, 4 middle) of what is
	// held, and `button` is which one a down or an up is about.
	//
	// That is different from `three.input.pointer` in the way that matters: this
	// one goes through the hit test, so it does not fire through an open menu, a
	// modal or whatever the host painted over the panel, and a press captures so
	// a drag survives leaving the node. A press, a release and the wheel are
	// consumed; a bare move is not, so a pointer passing over still reaches a
	// scroll above it. It is what a timeline, a curve editor or a gizmo is made
	// of, and the panel does not have to know where it was put.
	draw(ops) {
		alone('draw');
		if (ops === null || ops === undefined) { H.uiClear(); return; }
		if (!Array.isArray(ops)) throw new TypeError('three.ui.draw(ops) wants an array of ops');
		H.uiSet(normalise({ type: 'draw', ops }, 'root'));
	},

	// Takes the interface down, widgets included — this is the verb that says
	// "none of it", so it unmounts rather than refusing. The debug overlay is
	// not part of the interface and stays.
	clear() {
		composed.clear();
		H.uiClear();
	},

	// Re-render every widget whose state has changed, now, instead of when the
	// frame reaches `ui.widgets`. A script only needs it to look at an interface
	// without drawing a frame first — a test, or a screenshot taken straight
	// after a mutation.
	flush() { composed.flush(); },

	// One keyed node, one or more of its values. This is the verb a HUD uses:
	//
	//   three.frame(() => three.ui.patch('fps', { text: `${fps | 0} fps` }));
	//
	// The fields it accepts are the ones that are values rather than structure —
	// text, value, checked, open, selected, offset, disabled, color, min, max,
	// size — plus `ops`, `options`, `rows` and `menus`, which replace a list
	// wholesale. Anything that would change the shape of the tree is a `set`.
	patch(key, props) {
		H.uiPatch(String(key), patchFields(key, props, 'three.ui'));
	},

	// Adds an icon a `tree` row can name, and answers its number.
	//
	//     three.ui.icon('crate', '<svg viewBox="-9 -9 18 18" ...>', { color: 0xf0a040 });
	//     new Tree([{ label: 'box', icon: 'crate' }])
	//
	// The SVG is drawn on an 18-unit viewBox centred on its origin, tinted
	// `color` (`currentColor` strokes and fills take the tint). `off` is the SVG a
	// switch draws while it is off, in `dim`, for an open eye and a shut one;
	// without it the same SVG is drawn dimmer. The built-in names are scene,
	// model, mesh, skeleton, light, camera, eye and eye_shut. A name used again
	// replaces what the name resolves to; rows built before keep the old number.
	icon(name, svg, options) {
		const opts = options ?? {};
		const id = H.uiIcon(
			String(svg),
			colour(opts.color ?? [0.92, 0.93, 0.95, 1], 'three.ui.icon color'),
			colour(opts.dim ?? [0.40, 0.42, 0.50, 1], 'three.ui.icon dim'),
			opts.off === undefined ? '' : String(opts.off));
		ICON_IDS.set(String(name), id);
		return id;
	},

	// What a string will take, as [width, height] in pixels.
	//
	// Drawing text by hand is arithmetic without it — centring a readout inside
	// an arc is a measured width — and this is the same measurement cui makes
	// when it lays the glyphs down, so positioning by it lands where they go.
	measure(text, options) {
		const opts = options ?? {};
		return H.uiMeasure(String(text ?? ''), num(opts.font, 'three.ui.measure font'), num(opts.size, 'three.ui.measure size'));
	},

	// Where a native plugin has offered to let a script draw, if one has.
	//
	// `{ present, generation, x, y, width, height }`. A host loaded with `--plugin` can
	// name an element of its OWN layout as the place a snapshot goes, and then
	// `set` lands in that pane instead of over the top of the application. With
	// no plugin, or with one that has offered nothing, `present` is false and
	// `set` behaves exactly as it always has: the whole frame is yours.
	//
	// A snapshot does not survive the slot. The pane can be closed, or its tab
	// switched, and cui recycles what was in it — so a panel written against an
	// editor watches the generation and draws itself again:
	//
	//     let seen = -1;
	//     three.systems.frame('panel', () => {
	//       const slot = three.ui.slot;
	//       if (!slot.present) return;
	//       if (slot.generation !== seen) { seen = slot.generation; three.ui.set(panel(slot)); }
	//       three.ui.patch('count', { text: `${n}` });
	//     });
	//
	// `width` and `height` are the pane's, in the same points every other number
	// in this file is in, and are zero for the one frame between the plugin
	// offering the slot and cui laying it out.
	//
	// `x` and `y` are the pane's top-left corner in window points, and they are
	// there for one job: `three.input.pointer` is the WINDOW's and knows nothing
	// about panes, so a panel that draws its own controls with `three.ui.draw`
	// subtracts them to hit-test:
	//
	//     const p = three.input.pointer;
	//     const local = { x: p.x - slot.x, y: p.y - slot.y };
	//
	// Widgets in a snapshot never need this — cui lays them out and cui hit-tests
	// them. Note that the reading is global, so it is true through an open menu
	// the host painted over the pane; a `draw` node does not own the pointer yet.
	get slot() {
		return H.uiSlot();
	},

	// How big the whole interface is drawn — 1 is the size every number in this
	// file is written against, 1.25 makes everything a quarter bigger.
	//
	//   three.ui.scale = 1.25;
	//
	// It is a scale on the COORDINATE SPACE, not a font setting: the tree is
	// laid out in a space that much smaller and stretched back over the frame,
	// so the built-in chrome no script can reach — a menu bar's height, a
	// dialog's title, a file browser's rows — grows with everything else. Text
	// is rasterised at the frame's own density, so it gets bigger, not blurrier.
	//
	// The one thing it moves: `three.ui.draw` and a `draw` node's own
	// coordinates are the interface's, and `three.input.pointer` is the
	// window's. At a scale other than 1 a reticle at the cursor divides:
	//
	//   const p = three.input.pointer, s = three.ui.scale;
	//   three.ui.draw([{ op: 'circle', center: [p.x / s, p.y / s], radius: 8 }]);
	get scale() { return H.uiScale(); },
	set scale(value) { H.uiScale(value); },

	// Sets the global CUI theme for built-in widgets. Omitted fields fall back
	// to CUI's built-in DARK_THEME.
	setTheme(theme = {}) {
		const out = {};
		for (const k of ['surface', 'panel', 'control', 'hover', 'active', 'border', 'accent', 'accentHover', 'onAccent', 'text', 'muted', 'danger', 'dangerBg', 'success', 'shadow']) {
			if (theme[k] !== undefined && theme[k] !== null) out[k] = readColor(theme[k], `three.ui.setTheme ${k}`);
		}
		if (theme.textSize !== undefined) out.textSize = num(theme.textSize, 'three.ui.setTheme textSize');
		if (theme.radius !== undefined) out.radius = num(theme.radius, 'three.ui.setTheme radius');
		H.uiTheme(out);
	},

	// Pixels on the GPU for an `image` op, answered as a handle:
	//
	//   const tex = three.ui.texture({ width, height, channels: 3, pixels });
	//   three.ui.draw([{ op: 'image', at: [10, 10], size: [256, 256], texture: tex }]);
	//
	// Pass the handle back to replace its pixels — the same size is a copy
	// into the image already there, cheap enough for a preview that changes
	// every step:
	//
	//   three.ui.texture(nextImage, tex);
	//
	// `pixels` is a Uint8Array of 1 (grey), 3 (RGB) or 4 (RGBA) channels per
	// pixel; `channels` defaults to what the length says. Pictures are sampled
	// bilinearly; `{ nearest: true }` in the third argument keeps pixel art crisp.
	texture(image, handle = 0, options = {}) {
		if (image === null || typeof image !== 'object') {
			throw new TypeError('three.ui.texture(image, handle?) takes { width, height, pixels }');
		}
		const width = num(image.width, 'three.ui.texture width');
		const height = num(image.height, 'three.ui.texture height');
		const pixels = image.pixels ?? image.data;
		if (!ArrayBuffer.isView(pixels)) throw new TypeError('three.ui.texture: pixels is a Uint8Array');
		const channels = image.channels ?? (width * height > 0 ? pixels.byteLength / (width * height) : 0);
		return H.uiTexture(pixels, width, height, channels, handle ?? 0, !options.nearest);
	},

	// Gives a texture back; the next `texture` call may reuse it.
	freeTexture(handle) { if (handle) H.uiTextureFree(handle); },
};
