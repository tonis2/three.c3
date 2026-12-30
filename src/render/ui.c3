<*
 The interface layer: a cui canvas drawn over the finished frame.

 `c3c test --trust=full --test-noleak --test-filter three_tests::ui`

 ## Where it sits

 Fourth in `Renderer.record_scene`'s list, after the post chain and before
 `target.close`:

     prepare -> shadow -> scene -> [post chain] -> [UI] -> close

 After post, because an interface that gets bloomed and tonemapped is not an
 interface. Into `target.color`, because that is the image the blit reads, the
 readback copies and the MCP screenshot returns — so what an agent sees and what
 a person sees are the same picture, and neither needs a window.

 ## The one file that imports cui

 Everything in this project is `module three`, and cui has a `Cursor`, a `Camera`
 and a `Texture` of its own. Keeping the import here means one file has to
 qualify rather than every file having to. Nothing below leaks a `cui::` type
 into a signature the rest of the project calls: the tree crosses as `UiNodeSpec`
 and `UiOp`, which are numbers, strings and enums of this project's own, and the
 callbacks leave through a function pointer. `js/bind_ui.c3` is written entirely
 against that vocabulary and never mentions cui.

 ## Nothing exists until something asks

 `Renderer.init` does not build this. A run with no interface allocates no
 buffers, parses no font and records no commands, so every existing frame is
 byte-identical to one from before this file — which is what makes the whole
 layer safe to carry in the headless tests. `set_overlay`, `set_tree` and
 `measure` are what bring it up.

 ## The root has two floors

 `ensure` builds a fixed frame that nothing below replaces:

     Stack (root, transparent to the pointer)
       |- Stack (content, transparent)   <- three.ui.set / three.ui.draw live here
       |- Anchored > Label               <- three.debug.overlay

 Two floors rather than one because the two verbs have different owners and
 different lifetimes: the overlay is one line the host wipes every frame, and the
 content is a script's snapshot that stays until it is replaced. Later siblings
 paint later, so the debug line is always legible over whatever a script drew.

 Both stacks set `ignores_pointer`. A full-frame container that did not would win
 every hit test in the window and turn the whole scene into a dead zone — cui
 tests the deepest rect containing the point whether or not its widget handles
 anything, which is the same reason `Label` sets the flag for itself.

 ## What it costs, and where that shows

 The interface's GPU time lands inside `stats().presentMs` rather than a phase of
 its own: the marks in `gpu/timing.c3` are BEGIN..POST..END and this draws
 between the last two. Worth a `uiMs` of its own once an interface is more than a
 panel.
*>
module three;

import std::collections::list;
import std::math;
import cui;
import cui::vulkan;
import cui::widgets;
import c3w;
import vk;

<*
 What the interface refuses.

 `UI_NO_SUCH_KEY` is the only one a script can provoke by writing a name wrong,
 and it is the reason `patch` is a fault rather than a silent no-op: a key that
 stopped matching after a `set` renamed a node is a HUD that quietly freezes, and
 finding out why costs an afternoon.
*>
excuse UI_NO_SUCH_KEY, UI_NO_TREE, UI_BAD_PARENT;

<*
 The font the interface draws with, in the binary rather than on disk.

 The same argument `js/runtime.c3` makes for the prelude: a renderer that needs
 a file beside it to draw a line of text is a renderer that draws nothing from a
 different working directory, and the headless tests and the MCP server both run
 from wherever they were started. DejaVu Sans, under its own permissive licence.
*>
const char[*] UI_FONT = $embed("fonts/DejaVuSans.ttf");

// ============================================================================
// The drawing IR
// ============================================================================

<*
 The seven things cui can draw, and a picture.

 Every built-in widget's `paint` is some arrangement of these calls and nothing
 else, which is what makes a script handed this list as capable as a widget
 rather than a reduced version of one. All of them are antialiased SDFs and all
 of them land in the same single instanced draw call.
*>
enum UiOpKind : char
{
	RECT,
	CIRCLE,
	ELLIPSE,
	LINE,
	ARC,
	TEXT,
	SHADOW,
	// A rect filled with a texture from `UiLayer.texture` — a rendered image in
	// a panel. Not an eighth primitive: cui's rect already samples a texture
	// across its box, and this is that with the handle a script holds.
	IMAGE,
}

<*
 One drawing, in the coordinates of the element that holds it.

 A single flat struct rather than seven, because the list is homogeneous and a
 union keyed by `kind` would cost a tag anyway. Fields that mean nothing for a
 kind are zero, and `push_op` is the one place that decides what a kind reads.

 `text` is borrowed from the owning node's string list — see `UiNode.owned`. It
 outlives the element because the node does, and it is the reason `push_op`
 copies rather than storing what the caller passed.
*>
struct UiOp
{
	UiOpKind kind;
	// Rect top-left, circle/ellipse/arc centre, line start, text top-left.
	Vec2 at;
	// Rect size, ellipse radii, line end.
	Vec2 to;
	float radius;
	float thickness;
	// Arc angles, radians, 0 = +x and increasing clockwise (y points down).
	float start;
	float sweep;
	float blur;
	// Text em size in px; 0 uses cui's default.
	float size;
	uint font;
	Vec4 color;
	Vec4 border_color;
	float border_width;
	// Per-corner radius {TL, TR, BR, BL}.
	Vec4 corners;
	String text;
	// IMAGE only: a handle `UiLayer.texture` gave out, and optional UV sub-rect.
	uint texture;
	Vec4 uv;
}

<*
 A list of drawings as an element: `{ type: 'draw' }`, and what
 `three.ui.draw(ops)` is a tree of one.

 Written here rather than composed out of built-ins because there is no built-in
 for it — this is the widget that turns the `Painter` surface into data. It sizes
 by `size` per axis with zero meaning fill, so the screen-space verb is this node
 filling the root and the element-local case is the same widget under a Column.

 It takes the pointer only when a script asked it to. Decoration that swallowed
 clicks would be worse than useless over a viewport, and `Label` sets the same
 flag for the same reason.
*>
struct UiPainting (cui::Widget)
{
	Vec2 size;
	// Index into `UiLayer.nodes`, so a click can say which painting it was.
	uint node;
	bool clickable;
	bool hoverable;
	// The whole pointer — position, buttons, modifiers, wheel — rather than the
	// fact of a click. What a dopesheet, a curve editor or a gizmo is made of,
	// and the reason those are writable in JavaScript at all.
	bool pointing;
	// `solid` on a `draw` node. Carried here because `layout` below decides this
	// element's `ignores_pointer` every pass and would otherwise overwrite what
	// `push_node` set — so without it `solid` would mean one thing on every kind
	// and nothing on this one.
	bool blocking;
	// Re-pointed by `commit_tree` once the node's op list has stopped growing.
	UiOp[] ops;
}

fn Vec2 UiPainting.layout(&self, cui::Element* elem, cui::Constraints constraints) @dynamic
{
	elem.ignores_pointer = !self.clickable && !self.hoverable && !self.pointing && !self.blocking;
	return constraints.constrain(
		{
			self.size.x > 0 ? self.size.x : constraints.max.x,
			self.size.y > 0 ? self.size.y : constraints.max.y,
		}
	);
}

fn void UiPainting.paint(&self, cui::Element* elem, cui::Painter* painter) @dynamic
{
	foreach (op : self.ops)
	{
		switch (op.kind)
		{
			case RECT:
				painter.rect(
					op.at,
					op.to,
					{
						.color = (cui::Color)op.color,
						.border_color = (cui::Color)op.border_color,
						.border_width = op.border_width,
						.border_radius = op.corners,
					}
				);
			case CIRCLE:
				painter.circle(
					op.at,
					op.radius,
					{
						.color = (cui::Color)op.color,
						.border_color = (cui::Color)op.border_color,
						.border_width = op.border_width,
					}
				);
			case ELLIPSE:
				painter.ellipse(
					op.at,
					op.to,
					{
						.color = (cui::Color)op.color,
						.border_color = (cui::Color)op.border_color,
						.border_width = op.border_width,
					}
				);
			case LINE:
				painter.line(op.at, op.to, op.thickness, (cui::Color)op.color);
			case ARC:
				painter.arc(op.at, op.radius, op.start, op.sweep, op.thickness, (cui::Color)op.color);
			case TEXT:
				painter.text(op.at, op.text, { .font = op.font, .size = op.size, .color = (cui::Color)op.color });
			case SHADOW:
				painter.rect_shadow(op.at, op.to, op.blur, (cui::Color)op.color, op.corners);
			case IMAGE:
				if (op.texture == 0) break;
				painter.rect(
					op.at,
					op.to,
					{
						.texture = (cui::Texture)op.texture,
						.uv = op.uv,
						.border_color = (cui::Color)op.border_color,
						.border_width = op.border_width,
						.border_radius = op.corners,
					}
				);
		}
	}
}

<*
 The pointer, on the two terms a `draw` node can ask for it.

 `onClick` is the small one: a press is consumed so the pointer is captured and a
 release outside still resolves, and so the scene under it does not also get the
 click.

 `onPointer` is the whole thing — position, buttons, modifiers and wheel, every
 frame the pointer is here or captured. It is what makes a timeline, a curve
 editor or a gizmo writable in JavaScript, and the reason it is delivered HERE
 rather than read off `three.input.pointer` is that this is inside the hit test.
 A script polling the global pointer is told about a drag that started on an open
 menu, on a modal, on whatever the host painted over it; a script handed this one
 is not, because cui gave the event to the menu instead.

 What is consumed, and why it is not the same for every phase:

 - **PRESS** consumes, which is also what captures the pointer — a drag that
   leaves the node must keep arriving or every drag ends at the first edge.
 - **RELEASE** consumes, so the press and its release are one gesture.
 - **MOVE** does not, the rule `FileBrowser` follows: a pointer merely passing
   over a panel must still reach a `Scroll` above it. A move during a capture
   arrives regardless, which is the half a drag needs.
 - **SCROLL** consumes when the node asked for the pointer. A panel that draws
   its own timeline owns the wheel over it — that is what zooming a dopesheet is
   — and a node that wanted the wheel to fall through would not have asked.

 @return `True when this element took the event.`
*>
fn bool UiPainting.on_mouse(&self, cui::Element* elem, cui::MouseEvent event) @dynamic
{
	if (self.pointing) ui_fire(elem, ui_pointer_event(elem, event));

	if (self.clickable && event.button == cui::MouseButton.LEFT)
	{
		switch (event.kind)
		{
			case PRESS:
				return true;
			case RELEASE:
				bool inside = event.pos.x >= 0 && event.pos.y >= 0
					&& event.pos.x < elem.size.x && event.pos.y < elem.size.y;
				if (inside) ui_fire(elem, { .kind = UiEventKind.CLICK });
				return true;
			default:
				break;
		}
	}

	if (!self.pointing) return false;
	return event.kind != cui::MouseEventKind.MOVE;
}

<*
 One cui mouse event as the flat `UiEvent` everything here crosses on.

 The position is the ELEMENT's, not the window's. A hit-tested widget is told
 where the pointer is inside itself, and a script handed window coordinates would
 have to subtract an origin — which is `three.ui.slot` all over again, on a node
 whose whole point is that it does not have to know where it was put.

 Buttons and modifiers are read off the frame's input rather than off the event,
 because `MouseEvent.button` says which button this edge is about and says
 nothing about the other two. A drag with the right button held is one test on
 `buttons`, and shift-dragging is one test on `modifiers`.
*>
fn UiEvent ui_pointer_event(cui::Element* elem, cui::MouseEvent event) @local
{
	cui::Input* input = &elem.ui.input;

	UiPointerPhase phase;
	switch (event.kind)
	{
		case PRESS:   phase = UiPointerPhase.DOWN;
		case RELEASE: phase = UiPointerPhase.UP;
		case SCROLL:  phase = UiPointerPhase.WHEEL;
		default:      phase = UiPointerPhase.MOVE;
	}

	uint buttons;
	if (input.down[0]) buttons |= 1;
	if (input.down[1]) buttons |= 2;
	if (input.down[2]) buttons |= 4;

	uint modifiers;
	if (input.key_down((cui::Key)cui::Key.LEFT_SHIFT) || input.key_down((cui::Key)cui::Key.RIGHT_SHIFT))
	{
		modifiers |= 1;
	}
	if (input.key_down((cui::Key)cui::Key.LEFT_CTRL) || input.key_down((cui::Key)cui::Key.RIGHT_CTRL))
	{
		modifiers |= 2;
	}
	if (input.key_down((cui::Key)cui::Key.LEFT_ALT) || input.key_down((cui::Key)cui::Key.RIGHT_ALT))
	{
		modifiers |= 4;
	}
	if (input.key_down((cui::Key)cui::Key.LEFT_SUPER) || input.key_down((cui::Key)cui::Key.RIGHT_SUPER))
	{
		modifiers |= 8;
	}

	return {
		.kind = UiEventKind.POINTER,
		.phase = phase,
		.at = event.pos,
		.buttons = buttons,
		.modifiers = modifiers,
		// Which button this edge is about, for DOWN and UP. `MouseButton`'s own
		// order, which is the order `Cursor` already carries them in.
		.index = (usz)event.button.ordinal,
		.value = event.scroll,
		.wheel_x = event.scroll_x,
	};
}

fn void UiPainting.on_hover(&self, cui::Element* elem, bool entered) @dynamic
{
	if (!self.hoverable) return;
	ui_fire(elem, { .kind = UiEventKind.HOVER, .flag = entered });
}

<*
 A stack that hugs what is in it: `{ type: 'stack', wrap: true }`.

 cui's `Stack` fills, which is right for a scrim and for the root and wrong for a
 panel. A card with a background is a `Rectangle` behind a `Padding`, and a Stack
 that fills makes that card the size of the window — so what a script is left
 with is arithmetic: measure the line height, add up the rows, add the insets and
 write the total into the stack by hand. That total stops being true the moment a
 row is added, which is the kind of wrong that looks like a layout bug.

 So the LAST child is the content and everything before it is decoration. The
 content is measured against the space on offer, the decoration is then laid out
 TIGHT to what came back, and the element is the content's size. It is
 `DialogFrame`'s shape — cui builds its own panels this way — with the title bar
 left out.
*>
struct UiWrap (cui::Widget)
{
	// A fixed axis still wins; zero hugs the content child on that axis.
	Vec2 size;
}

<*
 Measures the content child and fits everything else to it.

 @param elem : `The element this widget is attached to.`
 @param constraints : `The size range offered by the parent.`
 @return `The content's size, with any fixed axis substituted in.`
*>
fn Vec2 UiWrap.layout(&self, cui::Element* elem, cui::Constraints constraints) @dynamic
{
	sz count = elem.children.len();
	if (count == 0) return constraints.constrain(self.size);

	// A fixed axis is what the content is OFFERED and not merely what this
	// element reports: measuring against the whole window and then shrinking
	// afterwards is how a slider in a 220-wide card comes out window-wide.
	// `Column` caps its children the same way and for the same reason.
	Vec2 room = {
		self.size.x > 0 ? math::min(self.size.x, constraints.max.x) : constraints.max.x,
		self.size.y > 0 ? math::min(self.size.y, constraints.max.y) : constraints.max.y,
	};

	Vec2 content = elem.layout_child(count - 1, cui::loose(room));
	Vec2 own     = constraints.constrain(
		{
			self.size.x > 0 ? self.size.x : content.x,
			self.size.y > 0 ? self.size.y : content.y,
		}
	);

	// Tight rather than loose: a background `Rectangle` fills what it is offered,
	// and what it must be offered is the panel rather than the window.
	for (sz i = 0; i < count - 1; i++) elem.layout_child(i, cui::tight(own));
	return own;
}

// ============================================================================
// The node IR
// ============================================================================

<*
 Every node type a snapshot may name.

 The first eight are layout and hold nothing but numbers; the next three paint;
 the six after those are the interactive built-ins, and the only thing they add
 is a function. The last four are cui's application widgets — a confirmation, a
 menu bar, a directory listing and a floating panel. `js/prelude/ui.js` maps the
 `type` string onto these and refuses anything else by name, so a typo is a
 message rather than a missing panel.

 Those four were once absent under the note that cui's application widgets "are
 not snapshot-shaped: their contents are function pointers cui evaluates rather
 than subtrees it holds". Of the three that hold no children it was never true:
 a `ConfirmDialog` is four strings and two callbacks, a `MenuBar` is `Select`'s
 options one level deeper, and a `FileBrowser` is a path and a list of patterns.

 Of `DIALOG` it *was* true, and it stopped being true when cui grew
 `Dialog.content` — an element the dialog BORROWS in place of the `ViewBuilder`
 it would otherwise call. The subtree that builder returns is released wholesale
 on close, which a snapshot cannot survive: cui would free elements this layer
 still keeps `UiNode` records for and hand the freed pointers back on the next
 open. A borrowed one is detached instead, kept whole with its widget state and
 its paint cache, and attached again unchanged. See `UiNode.content`.

 `AreaHost` is still absent. It is the same shape with the same answer, and it
 is item 9 rather than this one.

 Appended rather than inserted, and that is a rule rather than a preference:
 `js/prelude/ui.js`'s `KIND` table is these ordinals written out in JavaScript,
 and `bind_ui.c3` bounds-checks an incoming `k` against the last of them.
*>
enum UiNodeKind : char
{
	COLUMN,
	ROW,
	STACK,
	PADDING,
	GRID,
	CLIP,
	ANCHORED,
	SCROLL,
	RECT,
	LABEL,
	DRAW,
	BUTTON,
	CHECKBOX,
	SLIDER,
	SELECT,
	TREE,
	TEXTFIELD,
	CONFIRM_DIALOG,
	MENU,
	FILE_BROWSER,
	DIALOG,
	// A node editor: cards on a pannable plane, ports and wires between them.
	// Its nodes, ports and wires are three lists like a Tree's rows; its
	// children are `NODE_CARD`s.
	NODE_GRAPH,
	// One node's card in a graph, naming the node by index (`selected`), and
	// holding that node's body.
	NODE_CARD,
	// A row of a card's body that a port sits level with, naming the port by
	// index (`selected`).
	PORT_ROW,
	// A menu that opens at a point: the right-click menu, and a node editor's
	// "add a node" search.
	CONTEXT_MENU,
	// A hover tooltip wrapper around its child widget.
	TOOLTIP,
	// A scrubbable numeric field with click-to-type editing.
	DRAG_FLOAT,
}

<*
 Whether a kind takes the pointer on its own account.

 Everything else is decoration and gets `ignores_pointer` unless the snapshot
 said `solid`. The default is that way round because the interface is drawn over
 a scene somebody is looking at: a caption, a panel background and a health bar
 must not become dead zones, and the one that genuinely wants to block — a modal
 scrim — is rare enough to ask for it.

 `DRAW` is the one kind this cannot answer for, and it is not an omission: a
 painting takes the pointer when the SNAPSHOT attached a handler to it, which is
 a fact about a node rather than about a kind. `UiPainting.layout` decides it
 there, from the same three flags, and overwrites what this decided here.
*>
fn bool UiNodeKind.interactive(self)
{
	switch (self)
	{
		case SCROLL:
		case BUTTON:
		case CHECKBOX:
		case SLIDER:
		case SELECT:
		case TREE:
		case TEXTFIELD:
		case CONFIRM_DIALOG:
		case MENU:
		case FILE_BROWSER:
		case DIALOG:
		case NODE_GRAPH:
		case CONTEXT_MENU:
		case DRAG_FLOAT:
			return true;
		default:
			return false;
	}
}

<*
 What a `tree` takes of cui's `TreeStyle` beyond the common theme. Zero keeps the
 widget's default, field by field, so a script names only what it changes.
*>
struct UiTreeStyle
{
	float row_height;
	float indent;
	float icon_size;
	float toggle_width;
	float padding;
	Vec4 guide;
	Vec4 alternate;
	Vec4 highlighted;
	Vec4 trailing;
	Vec4 mark;
	Vec4 selected_text;
}

<*
 One node of a snapshot, as the binding hands it over.

 Flat and by value: every field is a number, an enum or a borrowed string, and
 the arrays a node needs — a Select's options, a Tree's rows, a painting's ops —
 arrive afterwards through `push_option` / `push_row` / `push_op`, because a
 widget borrows those and the list they live in must stop moving first.

 ## The `has_` flags

 A snapshot may leave a stateful field unsaid, and that is different from saying
 zero. `three.ui.set` rebuilds the tree, so a `TextField` whose text the snapshot
 does not name keeps what somebody typed into it and one that names an empty
 string is cleared. The five flags are the whole of that distinction; every other
 field is declarative and the snapshot always wins.
*>
struct UiNodeSpec
{
	UiNodeKind kind;
	// Borrowed for the call; `push_node` copies it. Empty for an unkeyed node.
	String key;

	// Layout
	float gap;
	float gap_y;
	Vec2 size;
	Vec2 cell;
	// Ordinals of cui::widgets::MainAlign and ::CrossAlign — `js/prelude/ui.js`
	// maps the names.
	uint main_align;
	uint cross_align;
	// {left, top, right, bottom}
	Vec4 insets;
	// {TL, TR, BR, BL}
	Vec4 radii;
	Vec2 margin;
	// Anchored's edges, as CrossAlign ordinals.
	uint anchor_h;
	uint anchor_v;
	// Blocks the pointer even though the kind is decoration — a modal scrim, or
	// a panel that must not let a drag through to the scene behind it.
	bool solid;
	// A `stack` that sizes to its last child instead of filling — see `UiWrap`.
	bool wrap;
	// A `textfield` of paragraphs: it wraps, Return is a newline, and `size.y`
	// is its height. See cui's `TextField.multiline`.
	bool multiline;

	// A `dialog`'s two behaviours, and they belong to that one kind.
	//
	// `modal` makes the element itself the backdrop: it fills what it is
	// offered, dims it and swallows the presses that land on it.
	// `close_outside` is modal-only, and makes a press on that backdrop the
	// dismissal.
	//
	// **A `dialog` belongs in a `stack`**, and that is a rule rather than a
	// preference — see the DIALOG arm of `push_node` for the two reasons, both
	// of which are cui's rather than this file's.
	//
	// A modal inside the application's slot dims THE PANE and not the window, because
	// cui places and scrims a dialog against `Element.media` — the nearest
	// screen at or above it, which is the pane the application offered. That is the
	// right answer for a panel drawn inside an editor, and it is a fact about
	// cui rather than something to work around here.
	bool modal;
	bool close_outside;

	// Paint. The common theme rather than every field of every style struct:
	// a colour whose alpha is zero was not named, and the widget's own default
	// stands. `UI.md` §8.2 has the full field lists, and a style nobody can
	// reach from here is one more field on this struct rather than a redesign.
	Vec4 color;
	Vec4 border_color;
	float border_width;
	// The colour that says "on": checked, filled, selected, the handle.
	Vec4 accent;
	Vec4 hover_color;
	Vec4 press_color;
	Vec4 text_color;

	// Text
	String text;
	String suffix;
	// A `confirmDialog`'s heading and the words on its two answers — and, for a
	// `dialog`, the one line written across its bar. Fields of their own rather
	// than three more meanings for `text`, which is already the question being
	// asked: all four strings are present at once, and a snapshot that had to
	// spell three of them positionally would be unreadable.
	String title;
	String confirm_label;
	String decline_label;
	uint font;
	float text_size;

	// Values
	float value;
	float min;
	float max;
	float step;
	float speed;
	float curve;
	float offset;
	uint decimals;
	bool checked;
	bool disabled;
	usz selected;

	// A `fileBrowser`'s confinement, and the only field on this struct that is a
	// policy rather than a description. `root` is the absolute directory it opens
	// under and may not climb out of; `scheme` is the prefix its paths are
	// written back to JavaScript with. `js/bind_ui.c3` decides both — it leaves
	// them empty for a script's browser — and `ui_file_directory`
	// enforces them, because cui's `FileBrowser` has no notion of a root and this
	// binding does not change cui to give it one.
	//
	// An empty `root` is no confinement, which is not an oversight: it is the
	// same answer `JsRuntime.resolve_asset` gives a process with no assets
	// directory, where confining to nothing would refuse every path there is.
	String root;
	String scheme;

	// A `nodeGraph`'s view: which plane point is at its top-left, and the zoom.
	// Stateful like a scroll offset — the user pans it — so a snapshot that does
	// not name it (`has_view`) keeps where the user left it.
	Vec2 pan;
	float zoom;
	bool has_view;
	// A `contextMenu` with a search field. Its opening point rides on `margin`
	// and whether it is open on `checked`.
	bool searchable;
	// A `nodeGraph`'s colours; zero alpha keeps cui's own. The plane and its
	// grid, the cards, their headers and borders, the text, and the selection.
	Vec4 graph_plane;
	Vec4 graph_grid;
	Vec4 graph_card;
	Vec4 graph_header;
	Vec4 graph_border;
	bool graph_dots;
	bool graph_collapse;
	bool graph_group_move;
	bool graph_group_select;

	// Which of the five stateful fields the snapshot actually named.
	bool has_text;
	bool has_value;
	bool has_checked;
	bool has_selected;
	bool has_offset;

	// A `tree`'s look beyond the common theme; within it a zero means "keep the
	// default".
	UiTreeStyle tree_style;

	// Which callbacks the script attached. The widget gets a function pointer
	// only for the ones it did — an unhandled slider is a readout, and cui skips
	// the call rather than the binding refusing it.
	bool on_click;
	bool on_change;
	bool on_commit;
	bool on_submit;
	bool on_select;
	bool on_toggle;
	// A `tree`'s switch column and its right-press.
	bool on_row_toggle;
	bool on_row_context;
	bool on_hover;
	bool on_confirm;
	bool on_dismiss;
	bool on_choose;
	bool on_pointer;
	// A `nodeGraph`'s two: one handler for everything it reports, and the
	// question it asks while a wire is dragged — see `UiGraphEvent`.
	bool on_graph;
	bool on_query;
	bool on_view;
}

<*
 What a widget did, on its way out to whoever is listening.

 One struct for every kind rather than one per callback, because the far side is
 a table lookup either way and a script's handler signature is decided by the
 node type it attached to, not by this.
*>
enum UiEventKind : char
{
	CLICK,
	HOVER,
	TOGGLE,
	SLIDE,
	COMMIT,
	PICK,
	ROW_SELECT,
	ROW_TOGGLE,
	TEXT_CHANGE,
	TEXT_SUBMIT,
	CONFIRM,
	DISMISS,
	MENU_PICK,
	FILE_CHOOSE,
	FILE_SELECT,
	FILE_DIRECTORY,
	POINTER,
	// A `dialog` the USER put away — the close glyph, ESC, or a press on the
	// backdrop of one that closes outside. Not the script's own
	// `patch({ open: false })`, which is a thing the script already knows about;
	// see `ui_dialog_close`.
	DIALOG_DISMISS,
	// Anything a `nodeGraph` reports; `UiEvent.graph` says what.
	GRAPH,
	// A `contextMenu` item chosen; `index` is which.
	MENU_CHOOSE,
	// A `tree`'s right-edge switch (the eye): `index` the row, `item` the column.
	ROW_SWITCH,
	// A right-press on a `tree` row: `index` the row, `at` where, in the window.
	ROW_CONTEXT,
}

<*
 What a GRAPH event is about. One event kind with a sub-kind rather than eleven
 kinds, because the far side hands them all to one handler that fans out by
 name — see `UiEvent` for which fields each one fills.
*>
enum UiGraphEvent : char
{
	SELECT, // target = node or -1, item = SelectMode
	BOX, // list = nodes, item = SelectMode
	MOVE, // at = delta in plane units, flag = done
	CONNECT, // index = output port, item = input port; also the query
	DISCONNECT, // index = wire
	WIRE_SELECT, // index = wire, item = SelectMode
	WIRE_DROPPED, // index = port, at = plane, screen
	CONTEXT, // index = GraphTarget, target = its index or -1, at = plane, screen
	COMMAND, // index = GraphCommand
	ADD, // at = plane, screen
	VIEW, // at = pan, value = zoom
	COLLAPSE, // target = node
	GROUP_MOVE, // index = group, at = delta, item = resize (0/1), flag = done
	GROUP_SELECT, // index = group, item = SelectMode
}

<*
 Which edge of the pointer a POINTER event is.

 Four rather than one flag apiece, because a script switches on this once and a
 panel that had to work out "a press this frame that was not a press last frame"
 is a panel reimplementing the edge detection cui already did.
*>
enum UiPointerPhase : char
{
	MOVE,
	DOWN,
	UP,
	WHEEL,
}

struct UiEvent
{
	UiEventKind kind;
	// TOGGLE's new state, HOVER's entered/left.
	bool flag;
	// SLIDE and COMMIT, and POINTER's vertical wheel delta.
	float value;
	// POINTER's horizontal wheel delta. A field of its own rather than a second
	// meaning for something: a trackpad sends both at once, and a timeline that
	// pans on one axis and zooms on the other needs to tell them apart.
	float wheel_x;
	// POINTER, in the node's OWN coordinates — see `ui_pointer_event`.
	Vec2 at;
	// POINTER's phase, and the only field that says which edge this is.
	UiPointerPhase phase;
	// POINTER: which buttons are held, as bits in `cui::MouseButton` order —
	// 1 left, 2 right, 4 middle. The state during the event, so a drag is one
	// test rather than a flag the script has to keep itself.
	uint buttons;
	// POINTER: shift, ctrl, alt, super, as bits in that order.
	uint modifiers;
	// PICK, ROW_SELECT and ROW_TOGGLE. MENU_PICK's is which title on the bar,
	// and POINTER's is which button a DOWN or an UP is about.
	usz index;
	// MENU_PICK's entry under that title, and the only event with two ordinals.
	// A bar is a list of lists, and a flat item number would make a script that
	// wanted to know what was clicked count the length of every menu before it —
	// which is a thing it would then have to keep in step with its own data.
	usz item;
	// TEXT_CHANGE, TEXT_SUBMIT and the three FILE_ events. Borrowed for the call
	// only — it is the widget's own buffer and the next keystroke rewrites it,
	// or a temporary that the frame's pool takes back.
	String text;
	// GRAPH: what about, and the fields only it needs — a signed index (a
	// click on empty space is node -1), a point on screen beside `at` on the
	// plane, and a box's nodes, borrowed for the call.
	UiGraphEvent graph;
	sz target;
	Vec2 screen;
	usz[] list;
}

<*
 Where an event goes. `js/bind_ui.c3` installs one; a layer with none drops
 every callback, which is what the tests without a script want.
*>
alias UiListener = fn void(void* host, uint node, UiEvent event);

<*
 One node of a `nodeGraph` as the binding hands it over — this project's own
 vocabulary, converted to cui's in `push_graph_node`. `flags` are bits:
 selected 1, error 2, running 4, muted 8.
*>
struct UiGraphNode
{
	Vec2 pos;
	float width;
	String title;
	String tag;
	Vec4 header;
	uint flags;
	float progress;
}

struct UiGraphPort
{
	usz node;
	bool output;
	String label;
	Vec4 color;
	bool square;
	bool hollow;
}

struct UiGraphWire
{
	usz from;
	usz to;
	Vec4 color;
	bool selected;
}

struct UiGraphGroup
{
	Vec2 pos;
	Vec2 size;
	String title;
	Vec4 color;
	bool selected;
}

struct UiMenuEntry
{
	String label;
	String category;
	String hint;
	bool disabled;
}

<*
 A question a widget asks and waits on: a `nodeGraph` asking whether a wire may
 run between two ports, while it is being dragged. A layer with none answers
 yes.
*>
alias UiQuery = fn bool(void* host, uint node, UiEvent event);

<*
 One live node: its element, its key, and everything the widget borrows.

 The strings are `DString` rather than a shared arena because a `DString` in C3
 is a pointer to the block — so a `List{DString}` can grow without moving what a
 widget is pointing at, and a `patch` can rewrite one label without touching the
 rest. An arena would have to be rebuilt on every patch or leak on every frame.
*>
struct UiNode
{
	UiNodeKind kind;
	cui::Element* element;
	DString key;
	// The widget's own strings — a label, a placeholder, a suffix. They live as
	// long as the node.
	List{DString} owned;
	// The strings the three arrays below borrow, kept apart from `owned` because
	// a `patch` that replaces a list must free exactly those and not the label
	// the widget is still holding.
	List{DString} listed;
	// The one string `patch` writes, reused rather than appended to `owned`. A
	// HUD patches its readout every frame, and a copy per patch would be a leak
	// that only shows up after an hour of play.
	DString patched;
	// Views into `listed`, re-pointed at the widget by `repoint`.
	List{String} options;
	List{cui::widgets::TreeRow} rows;
	List{UiOp} ops;
	// A `menu`'s two levels. The bar borrows `menus`, and each `Menu` in it
	// borrows a run of `items` — one list for every dropdown rather than a list
	// per menu, because a `Menu[]` has to be contiguous and a list of lists would
	// be a second allocation per title that `drop_list` would then have to walk.
	// Which run belongs to which title is carried in `Menu.items.len` while the
	// pushes are happening; `repoint` is where the pointers are filled in.
	List{cui::widgets::Menu} menus;
	List{cui::widgets::MenuItem} items;
	// A `nodeGraph`'s three lists and a `contextMenu`'s entries, borrowed the
	// same way; their strings are in `listed`.
	List{cui::widgets::GraphNode} graph_nodes;
	List{cui::widgets::GraphPort} graph_ports;
	List{cui::widgets::GraphWire} graph_wires;
	List{cui::widgets::GraphGroup} graph_groups;
	List{cui::widgets::ContextMenuItem} entries;

	// A `fileBrowser`'s confinement, copied off the spec and pointing into
	// `owned` — the directory it may not climb out of and the prefix its paths
	// are written back with. Empty on every other kind.
	String root;
	String scheme;

	// A `dialog`'s body: the element its children hang from, built by this layer
	// and BORROWED by cui through `Dialog.content`. Null on every other kind.
	//
	// It exists because a `Dialog` is the one kind here whose contents cui would
	// otherwise own. Closing the panel detaches this element rather than
	// releasing it and re-opening attaches the same one, so every `UiNode.element`
	// underneath a dialog stays valid across a close — and with it the text in a
	// field, the offset of a list and the paint cache of everything in between.
	//
	// cui never frees it; `release_borrowed` does, and it has to run after the
	// subtree holding it has gone. `Ui.release` reaching a borrowed child through
	// its parent detaches it and `Ui.release` called ON it frees it — one
	// function told apart by which side of the recursion it is on, which is
	// exactly how the owner gives a borrowed element back.
	cui::Element* content;
}

fn void UiNode.free(&self)
{
	foreach (str : self.owned) str.free();
	self.owned.free();
	if (self.patched) self.patched.free();
	self.drop_list();
	self.listed.free();
	self.options.free();
	self.rows.free();
	self.ops.free();
	self.menus.free();
	self.items.free();
	self.graph_nodes.free();
	self.graph_ports.free();
	self.graph_wires.free();
	self.graph_groups.free();
	self.entries.free();
	if (self.key) self.key.free();
	*self = { };
}

<*
 Empties the arrays and the strings only they were holding.

 What a `patch` that replaces a draw list, a set of options or a set of rows does
 first. The widget's own label is in `owned` and survives, which is the whole
 reason the two lists are separate.
*>
fn void UiNode.drop_list(&self)
{
	foreach (str : self.listed) str.free();
	self.listed.clear();
	self.options.clear();
	self.rows.clear();
	self.ops.clear();
	self.menus.clear();
	self.items.clear();
	self.graph_nodes.clear();
	self.graph_ports.clear();
	self.graph_wires.clear();
	self.graph_groups.clear();
	self.entries.clear();
}

<*
 Copies a string into the node and answers with a view that outlives the frame.

 Every string a cui widget holds is borrowed and must outlive the element, and
 everything reaching this file came from a script value, a temp format or a
 stack buffer. One copy here is the whole of that rule.
*>
fn String UiNode.keep(&self, String text)
{
	DString held;
	held.init(mem, text.len);
	held.append(text);
	self.owned.push(held);
	return held.str_view();
}

<*
 The same copy, for a string one of the node's arrays borrows. Freed by
 `drop_list` rather than living as long as the node.
*>
fn String UiNode.keep_listed(&self, String text)
{
	DString held;
	held.init(mem, text.len);
	held.append(text);
	self.listed.push(held);
	return held.str_view();
}

// ============================================================================
// The layer
// ============================================================================

<*
 The UI, the pass that draws it, and the answer to "did the interface take that
 click".

 Hangs off `Renderer` beside `post`, and like `post` it is inert until something
 uses it — see `active`. Its address is given to cui through `Ui.provide`, so it
 must not move while the interface is up; `Renderer` is already addressed by
 pointer everywhere for the MCP server's sake, which is what makes that true.

 Every `UiPanel` has one of its own as well, brought up over the panel's image
 by `ensure_sized`, in a panel that is heap-allocated for the same reason.
*>
struct UiLayer
{
	// Null until `ensure`. The whole of "is there an interface" — there is no
	// second enabled flag that could disagree with it.
	cui::Ui* ui;
	cui::vulkan::CanvasPass pass;
	cui::FontId font;
	cui::widgets::Theme theme;
	bool has_theme;

	// The lower floor of the fixed root: where a script's snapshot is grafted.
	// Never released, so `set_tree` is one unmount and one append rather than a
	// rebuild of everything including the debug line.
	cui::Element* content;

	// The one-line overlay: `three.debug.overlay` in pixels rather than in the
	// run's `debug` array. Owned here rather than built as a value widget,
	// because a `Label` borrows its string and this is the thing that keeps it
	// alive — see `set_overlay`.
	cui::widgets::Label overlay;
	DString overlay_text;
	// The label's own element, kept because invalidation is per element: cui
	// caches each element's paint output, so marking the root dirty relayouts
	// the tree and leaves the old glyphs exactly where they were.
	cui::Element* overlay_element;
	// Whether anything set the line since the last `expire_overlay`. What makes
	// the overlay *this frame's* — see there.
	bool overlay_fresh;

	// A `tree`'s icons by number (`icon - 1`): the outliner set `register_tree_icons`
	// seeds, then whatever a script adds with `three.ui.icon`. A fixed array, not a
	// List, because every tree built holds a slice of it and a growing List would
	// leave them pointing at freed memory; a tree built before an icon was added
	// simply does not know it until its next build.
	cui::widgets::TreeIcon* icon_table;
	usz icon_count;

	// The live snapshot: one record per node, in the order they were pushed, and
	// the element the whole thing hangs from.
	List{UiNode} nodes;
	cui::Element* tree;

	// The application's tree, grafted onto the same floor. Separate from `tree`
	// because the two have different owners: this one has no `UiNode` records
	// behind it and nothing here built it. Only one of the two is mounted at a
	// time — see `set_root` — unless there is a `slot`, which is the
	// arrangement where they compose instead.
	cui::Element* foreign;

	// Where a script's snapshot is grafted when the application has offered a place for
	// it *inside* its own layout. Null is the original arrangement: the snapshot
	// hangs from `content` and whichever of the two wrote last holds the floor.
	// See `set_slot`.
	cui::Element* slot;
	// Bumped whenever the offer is made or withdrawn. A slot going away takes
	// the snapshot with it, so a script reads this through `three.ui.slot` and
	// re-`set`s when the number moves — there is no callback, because a panel
	// that redraws itself from a frame system already has the one loop it needs.
	uint slot_generation;

	// How many times cui has asked for a frame — see `UiLayer.picture_serial`.
	uint frame_serial;

	// The snapshot being built, between `begin_tree` and `commit_tree`. Separate
	// from the live one so a tree that fails halfway leaves the interface exactly
	// as it was — a panel that half-disappeared because a colour was malformed is
	// worse than one that did not change.
	List{UiNode} building;
	cui::Element* pending;
	bool open;
	// Which node of the build had the keyboard before it, or -1. Focus is the one
	// piece of interactivity a rebuild would silently drop: `Ui.release` hands it
	// to the parent, so typing would stop dead on the first `set` a HUD made.
	int pending_focus;

	// Where a widget's callback goes. Null is a perfectly good answer — the
	// tests build trees with no script behind them.
	UiListener listener;
	void* host;
	UiQuery query;
	// True only while `process_input` is on the stack. A handler that calls
	// `three.ui.set` would otherwise restructure the tree cui is mid-dispatch on,
	// which is the one thing cui's own docs say a handler must not do.
	bool dispatching;

	// True only while `patch` is closing a `dialog`. `Dialog.set_open` runs
	// `on_close` for every dismissal — cui's own wording is "whoever asked for
	// the close" — and a script that has just written `open: false` does not
	// need to be told that the panel it closed is closed. cui guards
	// `ConfirmDialog.withdraw` the same way with its `answering` flag; `Dialog`
	// has no such guard, so the guard lives here. See `ui_dialog_close`.
	bool closing_dialog;

	// How many target pixels one interface point is worth. 1.0 is "the pixels
	// the target is in", which is where this started and what every existing
	// script is written against; 1.25 lays the whole interface out in a space
	// that much smaller and stretches it back over the same target, so every
	// widget, glyph and margin — cui's own chrome included, which no script can
	// reach — comes out that much bigger. Text stays sharp: the atlas is signed
	// distance fields and the pass rasterises at the target's own density.
	//
	// The one contract it bends is `three.ui.draw`: those coordinates are the
	// interface's, so a HUD positioned from `three.input.pointer` divides by
	// this. `apply_scale` is the only writer, and it re-lays the tree out.
	float scale;
	// User zoom multiplier (0 means 1.0) and display backing scale (0 means 1.0).
	float user_scale;
	float window_scale;
	// When true, the layer stays allocated and mounted but is skipped during
	// drawing and input hit-testing.
	bool hidden;

	// The target's extent in pixels, as `ensure` and `resize` last saw it. Kept
	// because `set_scale` has to re-size the Ui and is not handed a target.
	Vec2 extent;

	// True only while a file browser is being sent back inside its root. See
	// `ui_file_directory`: the send lands in the same handler, and without this
	// a root that cannot contain itself would recurse forever.
	bool confining;

	// Whether the interface took this frame's pointer and keyboard. Recomputed
	// by `feed`, read by the window loop — the click that presses a button must
	// not also orbit the camera or reach a script.
	bool wants_pointer;
	bool wants_keys;
	// The held keys a widget consumed the press of: not the script's until
	// they are let go, though the rest of the keyboard is. See `Ui.key_taken`.
	KeyBits taken;

	// Held keys, rebuilt each `feed` from the window's bitset. A field so the
	// list's storage is reused instead of reallocated sixty times a second.
	List{cui::Key} held;

	<*
	 The textures a script made with `three.ui.texture`, and the ones it gave back.

	 cui's texture array only grows — a handle is an index into the sampler array
	 the pipeline is built for — so a texture is never destroyed, only handed on.
	 A freed handle, or every handle of a context that closed, goes to `spare`,
	 and the next `texture` call reuses one before it grows the array. A gallery
	 of thumbnails that is rebuilt a hundred times therefore stays the size of
	 one gallery.
	*>
	List{uint} textures;
	List{uint} spare;

	// What a text field's ctrl+c and ctrl+v reach: the window's clipboard once
	// `use_window` has named one, and cui's own in-process copy before that or
	// without a window.
	cui::Clipboard clipboard;
}

const float UI_SCALE_MIN = 0.25f;
const float UI_SCALE_MAX = 4.0f;

<*
 Whether there is an interface to draw.

 The one question `record_scene` asks. False costs nothing: no upload, no
 rendering, no draw.
*>
fn bool UiLayer.active(&self) => self.ui != null && !self.hidden;

<*
 Whether the interface overlay is shown when a `Ui` exists.

 @return "True unless hidden with set_visible(false)"
*>
fn bool UiLayer.visible(&self) => !self.hidden;

<*
 Shows or hides the interface without destroying or unmounting the widget tree.

 Hiding clears pointer and keyboard capture so a hidden overlay stops taking
 input; showing requests a redraw so the tree appears on the next frame.

 @param visible : "True to show the overlay, false to hide it"
*>
fn void UiLayer.set_visible(&self, bool visible)
{
	if (self.hidden == !visible) return;
	self.hidden = !visible;
	if (self.hidden)
	{
		self.wants_pointer = false;
		self.wants_keys = false;
		self.taken = { };
	}
	else if (self.ui != null)
	{
		self.ui.request_frame();
	}
}

<*
 Brings the layer up, once.

 @param gpu : `Borrowed by the pass — device, allocator and queue. Must outlive the layer, which it does: both are fields of Renderer.`
 @param target : `The interface's coordinate space. A Cursor already arrives in these pixels, so nothing converts.`
*>
fn void? UiLayer.ensure(&self, Gpu* gpu, Target* target)
{
	return self.ensure_sized(gpu, target.extent, target.color_format);
}

<*
 Brings the layer up over an image of its own rather than the frame's target —
 what a `UiPanel` draws into.

 @param gpu : `Borrowed by the pass, and must outlive the layer.`
 @param extent : `The image's pixels: the space a Cursor fed to this layer arrives in.`
 @param format : `The colour format of the attachment record will draw into.`
*>
fn void? UiLayer.ensure_sized(&self, Gpu* gpu, vk::Extent2D extent, vk::Format format)
{
	if (self.ui != null) return;

	self.extent = { (float)extent.width, (float)extent.height };
	Vec2 size = self.points(self.extent);

	self.ui = cui::new_ui(size);
	// From here on a failure has to take the Ui down with it, or the next
	// `ensure` finds a half-built layer and returns happily.
	defer catch
	{
		self.ui.free();
		self.ui = null;
	}

	self.font = self.ui.load_font_bytes(UI_FONT[..])!;

	// FORMAT_UNDEFINED because `begin_overlay` gives the rendering no depth
	// attachment: cui never tests or writes depth, and the pass is compiled
	// against the attachments it will be recorded into.
	self.pass = cui::vulkan::new_canvas_pass(
		gpu.handle,
		&gpu.allocator,
		gpu.graphics,
		format,
		FORMAT_UNDEFINED,
		size
	)!;

	// The heap by name so writes from inside `@pool()` callbacks stay valid.
	self.overlay_text.init(mem, 0);
	self.held.init(mem, 0);
	self.nodes.init(mem, 0);
	self.building.init(mem, 0);
	self.textures.init(mem, 0);
	self.spare.init(mem, 0);
	self.icon_table = mem::new_array(cui::widgets::TreeIcon, TREE_ICON_MAX);
	self.register_tree_icons();

	// Reachable by type from every widget hook in the tree, which is how a
	// Button's callback finds its way back here — cui has no app type to name,
	// and this is its answer to that.
	self.ui.provide(self);
	self.ui.provide(&self.clipboard);
	if (self.has_theme) self.ui.provide(&self.theme);

	// An empty label pinned to the top-left. It measures to nothing and paints
	// nothing until `set_overlay` gives it a string, so bringing the layer up
	// does not put a mark on the frame.
	self.overlay = { .font = self.font, .size = 16.0, .color = cui::WHITE };
	self.overlay_element = self.ui.@node(&self.overlay);

	self.content = self.ui.@node((cui::widgets::Stack){ });
	// Both floors are transparent: a full-frame container that took the pointer
	// would win every hit test in the window and make the scene unclickable.
	self.content.ignores_pointer = true;

	cui::Element* root = self.ui.@node(
		(cui::widgets::Stack){ },
		self.content,
		self.ui.@node(
			(cui::widgets::Anchored){
				.h = cui::widgets::CrossAlign.START,
				.v = cui::widgets::CrossAlign.START,
				.margin = { 12, 12 },
			},
			self.overlay_element
		),
		self.ui.@node((cui::widgets::TooltipHost){ })
	);
	root.ignores_pointer = true;
	self.ui.build(root);
}

<*
 Sets the global CUI theme provided to all built-in widgets.

 @param theme : `The palette and typography defaults to apply.`
*>
fn void UiLayer.set_theme(&self, cui::widgets::Theme theme)
{
	self.theme = theme;
	self.has_theme = true;
	if (self.ui == null) return;
	self.ui.provide(&self.theme);
	self.ui.invalidate(cui::widgets::Theme);
}

<*
 The target the layer draws into changed extent: re-lay the tree out against
 the new pixels instead of the ones `ensure` first saw.

 A no-op before `ensure` beyond remembering the extent — there is no `Ui` yet to
 tell, and the layer's first `ensure` after the resize will build against the
 current extent anyway. `Ui.resize` itself is already a no-op when the size did
 not move, so this is safe to call on every `resize_target`, not just the ones
 that touch the UI.

 @param target : `The interface's new coordinate space — the same target ensure sized the layer to.`
*>
fn void UiLayer.resize(&self, Target* target)
{
	self.extent = { (float)target.extent.width, (float)target.extent.height };
	if (self.ui == null) return;
	self.ui.resize(self.points(self.extent));
}

<*
 Interface points from target pixels — the whole of what `scale` does, in one
 place so nothing divides by a zero `scale` on a layer nobody has scaled.

 @param pixels : `A size or a position in the target's pixels.`
 @return `The same thing in the coordinates the interface is laid out in.`
*>
fn Vec2 UiLayer.points(&self, Vec2 pixels)
{
	return self.scale > 0 ? pixels / self.scale : pixels;
}

fn void UiLayer.apply_scale(&self)
{
	float user = self.user_scale > 0.0f ? self.user_scale : 1.0f;
	float win = self.window_scale > 0.0f ? self.window_scale : 1.0f;
	float wanted = math::clamp(user * win, UI_SCALE_MIN, UI_SCALE_MAX);
	if (wanted == self.scale) return;
	self.scale = wanted;
	if (self.ui == null) return;
	self.ui.resize(self.points(self.extent));
}

<*
 Sets the user zoom multiplier, combined with the display backing scale from
 `set_window_scale` and clamped to `[UI_SCALE_MIN, UI_SCALE_MAX]`.

 @param scale : "User UI scale multiplier"
*>
fn void UiLayer.set_user_scale(&self, float scale)
{
	float wanted = math::clamp(scale, UI_SCALE_MIN, UI_SCALE_MAX);
	self.user_scale = wanted;
	self.apply_scale();
}

<*
 Sets the display backing scale reported by the window.

 Values that are zero, negative or NaN are ignored so a window that has not
 reported its scale yet leaves the current scale untouched.

 @param scale : "Display pixels per logical window point"
*>
fn void UiLayer.set_window_scale(&self, float scale)
{
	if (!(scale > 0.0f)) return;
	if (scale == self.window_scale) return;
	self.window_scale = scale;
	self.apply_scale();
}

<*
 Lays the whole interface out in a space `scale` times smaller and lets the pass
 stretch it back over the target: everything drawn comes out that much bigger,
 cui's own chrome — a menu bar's height, a dialog's title, a file browser's rows
 — included, which is the half a script cannot reach by writing its own numbers.

 Takes effect on the next frame; the tree is re-laid out here rather than
 rebuilt, so nothing anybody typed or scrolled is lost.

 @param scale : `Target pixels per interface point, clamped to [UI_SCALE_MIN, UI_SCALE_MAX]. 1 is the original coordinate space.`
*>
fn void UiLayer.set_scale(&self, float scale)
{
	float wanted = math::clamp(scale, UI_SCALE_MIN, UI_SCALE_MAX);
	float win = self.window_scale > 0.0f ? self.window_scale : 1.0f;
	self.user_scale = math::clamp(wanted / win, UI_SCALE_MIN, UI_SCALE_MAX);
	if (wanted == self.scale) return;
	self.scale = wanted;
	if (self.ui == null) return;
	self.ui.resize(self.points(self.extent));
}

fn void UiLayer.free(&self)
{
	if (self.ui == null) return;
	self.pass.free();
	// The dialog bodies first, and this is not tidiness. `Ui.free` releases from
	// the root and then frees the element ALLOCATIONS, and a borrowed child is
	// detached by that walk rather than recycled — so a body still hanging in an
	// open panel would have its widgets, its children list and its paint cache
	// freed by nobody. Handing them back here is the same handover `drop_tree`
	// makes, and the last one this layer gets to make.
	self.release_borrowed(&self.nodes);
	self.release_borrowed(&self.building);
	self.ui.free();
	self.ui = null;
	// Freed with every other element by `Ui.free` above, whichever image built it.
	self.foreign = null;
	self.slot = null;
	self.overlay_text.free();
	self.held.free();
	self.textures.free();
	self.spare.free();
	for (usz i = 0; i < self.icon_count; i++)
	{
		free(self.icon_table[i].svg);
		if (self.icon_table[i].svg_off.len > 0) free(self.icon_table[i].svg_off);
	}
	if (self.icon_table) free(self.icon_table);
	self.icon_table = null;
	self.icon_count = 0;
	foreach (&node : self.nodes) node.free();
	self.nodes.free();
	foreach (&node : self.building) node.free();
	self.building.free();
	self.tree = null;
	self.pending = null;
	self.content = null;
	self.open = false;
}

<*
 Points the layer at whoever wants to hear about clicks.

 A function pointer rather than a field of a known type, so this file stays free
 of `JsRuntime` and a test can listen without a JavaScript context.

 @param listener : `Called from inside feed. Null unbinds.`
 @param host : `Handed back to the listener untouched.`
*>
fn void UiLayer.on_event(&self, UiListener listener, void* host)
{
	self.listener = listener;
	self.host = host;
}

<*
 Installs the answerer for the questions widgets ask (see `UiQuery`), handed
 the same host as the listener.

 @param query : `Called from inside feed. Null answers every question yes.`
*>
fn void UiLayer.on_query(&self, UiQuery query)
{
	self.query = query;
}

// ============================================================================
// The one-line overlay
// ============================================================================

<*
 One line over the frame, replaced whenever it changes.

 The string is copied. A `cui::widgets::Label` borrows its text and must outlive the
 element, and the caller's is a script string, a temp-allocated format or a
 stack buffer — so this owns the only copy the widget ever sees, and re-points
 the widget at it because a `DString` moves when it grows.

 Empty text on a layer nothing has brought up stays inert: a run that never asks
 for an overlay never pays for one.

 @param gpu : `Only used to bring the layer up on the first non-empty line.`
*>
fn void? UiLayer.set_overlay(&self, Gpu* gpu, Target* target, String text)
{
	if (self.ui == null)
	{
		if (text.len == 0) return;
		self.ensure(gpu, target)!;
	}

	self.overlay_fresh = true;
	if (self.overlay_text.str_view() == text) return;

	self.overlay_text.clear();
	self.overlay_text.append(text);
	self.overlay.text = self.overlay_text.str_view();

	// On the label, not on the root. The text decides the label's size, so this
	// is a relayout rather than a repaint — and `request_layout` marks the
	// ancestors on its way up, which is the half that makes it correct to ask the
	// child rather than the parent.
	self.overlay_element.request_layout();
}

<*
 Drops the line unless the frame that just ran set it again.

 `three.debug.overlay` is documented as *one line, this frame, gone the next*,
 and a retained tree keeps whatever it was last given — so something has to take
 it away. Called at the top of the script frame in `js/frame_loop.c3`: a line set
 during the previous frame is still standing when this runs and survives, and one
 set two frames ago does not.

 Cheap to call every frame and cheap to feed every frame: a script writing the
 same string sixty times a second re-points nothing and invalidates nothing,
 because `set_overlay` compares before it copies.
*>
fn void UiLayer.expire_overlay(&self)
{
	if (self.ui == null) return;

	if (!self.overlay_fresh && self.overlay_text.len() > 0)
	{
		self.overlay_text.clear();
		self.overlay.text = "";
		self.overlay_element.request_layout();
	}
	self.overlay_fresh = false;
}

// ============================================================================
// The snapshot
// ============================================================================

<*
 Opens a build. Everything pushed until `commit_tree` goes into a tree nothing
 is looking at yet.

 Re-entrant only in the sense that it forgives a caller who abandoned the last
 one: an open build is discarded rather than being an error, because the
 alternative is a binding that can wedge the interface by throwing halfway
 through a tree.
*>
fn void? UiLayer.begin_tree(&self, Gpu* gpu, Target* target)
{
	self.ensure(gpu, target)!;
	if (self.open) self.abandon_tree();
	self.open = true;
	self.pending = null;
	self.pending_focus = -1;
}

<*
 Throws the half-built tree away and leaves the live one alone.

 The elements built so far are released back to the free-list; the *live* nodes
 were never touched, because a build only ever reads them.
*>
fn void UiLayer.abandon_tree(&self)
{
	if (self.ui == null) return;
	if (self.pending) self.ui.release(self.pending);
	// After the tree, never before: a dialog that reached a build has its body
	// hanging inside the subtree above, and releasing it first would leave the
	// panel holding a recycled element.
	self.release_borrowed(&self.building);
	foreach (&node : self.building) node.free();
	self.building.clear();
	self.pending = null;
	self.open = false;
	self.pending_focus = -1;
}

<*
 Swaps the built tree in for the live one.

 The order is the whole of it: the old subtree is unmounted *first*, so its
 elements are back on the free-list before the new one is grafted and the two
 never coexist; then the array views every widget borrows are re-pointed, now
 that the lists behind them have stopped growing; then the keyboard is put back
 where it was.
*>
fn void UiLayer.commit_tree(&self)
{
	if (!self.open) return;
	self.open = false;

	// A slot that went away since the last `set` — its pane was closed, or its
	// tab switched, and the application did not withdraw. Falling back to the floor is
	// the pre-slot arrangement rather than a panel that quietly fails to appear.
	if (self.slot && !self.attached(self.slot))
	{
		self.slot = null;
		self.slot_generation++;
	}

	// The application's tree loses the floor to a script's, by the same last-writer rule
	// `set_root` states from the other side. With a slot they compose
	// instead: the application keeps the floor and the snapshot lands inside it.
	if (self.slot == null) self.drop_foreign();

	// Conditional because in a slot the old snapshot can be gone already,
	// recycled with the application's subtree that held it — see `drop_tree`.
	if (self.tree && self.attached(self.tree)) self.ui.unmount(self.tree);
	self.tree = self.pending;
	self.pending = null;

	// The bodies the outgoing dialogs borrowed, now that the tree that held them
	// has been unmounted and cui has detached rather than freed them.
	self.release_borrowed(&self.nodes);
	foreach (&node : self.nodes) node.free();
	self.nodes.clear();
	foreach (node : self.building) self.nodes.push(node);
	self.building.clear();

	self.repoint();

	if (self.tree) (self.slot ? self.slot : self.content).append(self.tree);
	if (self.pending_focus >= 0 && (sz)self.pending_focus < self.nodes.len())
	{
		self.nodes[self.pending_focus].element.request_focus();
	}
	self.pending_focus = -1;
	self.ui.request_frame();
}

<*
 Hands every widget the array it borrows once `self.nodes` has stopped growing.
*>
fn void UiLayer.repoint(&self)
{
	foreach (&node : self.nodes) repoint_node(node);
}

fn void repoint_node(UiNode* node) @local
{
	if (node.element == null) return;
	switch (node.kind)
	{
		case SELECT:
			node.element.widget_as(cui::widgets::Select).options = node.options.array_view();
		case TREE:
			node.element.widget_as(cui::widgets::Tree).rows = node.rows.array_view();
		case DRAW:
			node.element.widget_as(UiPainting).ops = node.ops.array_view();
		case MENU:
			usz at = 0;
			foreach (&menu : node.menus)
			{
				usz count = menu.items.len;
				menu.items = node.items.array_view()[at : count];
				at += count;
			}
			node.element.widget_as(cui::widgets::MenuBar).menus = node.menus.array_view();
		case FILE_BROWSER:
			node.element.widget_as(cui::widgets::FileBrowser).mask = node.options.array_view();
		case NODE_GRAPH:
			cui::widgets::NodeGraph* graph = node.element.widget_as(cui::widgets::NodeGraph);
			graph.nodes = node.graph_nodes.array_view();
			graph.ports = node.graph_ports.array_view();
			graph.wires = node.graph_wires.array_view();
			graph.groups = node.graph_groups.array_view();
		case CONTEXT_MENU:
			node.element.widget_as(cui::widgets::ContextMenu).items = node.entries.array_view();
		default:
			break;
	}
}

<*
 The node an index names, in whichever table is the live one.

 A build in progress owns the indices `push_node` handed out; with none open the
 indices are the committed tree's, which is what a `patch` addresses. One
 accessor rather than two sets of functions, because the alternative is
 `push_option` and `add_option` differing by a single field lookup.
*>
fn UiNode* UiLayer.at(&self, uint node)
{
	if (self.open) return (sz)node < self.building.len() ? &self.building[node] : null;
	return (sz)node < self.nodes.len() ? &self.nodes[node] : null;
}

<*
 Clears the script's half of the interface, leaving the debug line alone.
*>
fn void UiLayer.clear_tree(&self)
{
	if (self.ui == null) return;
	if (self.open) self.abandon_tree();
	self.drop_tree();
}

<*
 Takes the snapshot down, releasing it only if it is still in a tree.

 On `content` the check never fails and this is the plain unmount it has always
 been: the layer put the snapshot there and nothing else can take it away. In a
 slot it can be gone already — cui releases a subtree children-first, so a pane
 that rebuilt recycled the snapshot before the application's own widget was told, and
 unmounting it a second time would corrupt the free-list.

 Reading a released element is defined rather than lucky: cui zeroes it and keeps
 the allocation on `all_elements`, so an orphan answers `parent == null` and the
 walk stops there. It cannot have been handed out again either, because cui only
 allocates elements in the build pass and a widget's `unmount` fires in the
 release that runs immediately before it.
*>
fn void UiLayer.drop_tree(&self)
{
	if (self.tree)
	{
		if (self.attached(self.tree)) self.ui.unmount(self.tree);
		self.tree = null;
	}
	self.release_borrowed(&self.nodes);
	foreach (&node : self.nodes) node.free();
	self.nodes.clear();
	self.ui.request_frame();
}

<*
 Hands cui back every body a `dialog` in this table borrowed.

 The counterpart of `Dialog.content`, and the whole of this layer's half of the
 borrowing contract: cui detaches a borrowed child and never frees one, so the
 element goes back to the free-list here or it does not go back at all.

 Normally it runs AFTER whatever was holding the body has been released, which
 detached the body and left it with no parent — as has a dialog that never
 opened. `Ui.release` on a borrowed element frees it like any other; only the
 recursion through a parent is filtered.

 `UiLayer.free` is the exception: it runs this first, so that a body hanging in
 an open panel is not left to nobody when `Ui.free` frees the allocations. That
 body still has its parent, and `Ui.release` does not take an element out of its
 parent's children — the panel would keep a recycled, zeroed element that the
 walk from the root then released a second time, panicking on its typeless
 widget ("No method 'unmount' could be found on target"). So a body with a
 parent goes through `Ui.unmount`, which takes it out first.

 @param table : `The live nodes or the half-built ones, whichever is going away.`
*>
fn void UiLayer.release_borrowed(&self, List{UiNode}* table)
{
	if (self.ui == null) return;
	foreach (&node : *table)
	{
		cui::Element* body = node.content;
		if (body == null) continue;
		if (body.parent != null)
		{
			self.ui.unmount(body);
		}
		else
		{
			self.ui.release(body);
		}
		node.content = null;
	}
}

<*
 Takes the application's tree off the floor, releasing it only if it is still on one.

 Conditional for the same reason `drop_tree` is, and against a narrower mistake:
 an application that released its own root without saying so. That was always a
 contract violation and is not one this can repair — the pointer is gone either
 way — but unmounting a recycled element would corrupt cui's free-list, and
 forgetting it merely loses a tree that is already lost.
*>
fn void UiLayer.drop_foreign(&self)
{
	if (self.foreign == null) return;
	if (self.attached(self.foreign)) self.ui.unmount(self.foreign);
	self.foreign = null;
}

// Whether an element still hangs from this Ui at all. Linear in the depth of the
// tree and asked once per `set`, not per frame.
fn bool UiLayer.attached(&self, cui::Element* element)
{
	for (cui::Element* walk = element; walk != null; walk = walk.parent)
	{
		if (walk == self.ui.root) return true;
	}
	return false;
}

<*
 The `cui::Ui` an application builds its own interface into.

 The one verb that hands the caller something of cui's rather than a value of
 this project's: `UiNodeSpec` exists so `js/bind_ui.c3` never names a cui type,
 and an application linked against the same cui has no such problem.

 This was a `void*` for as long as three loaded applications as native plugins,
 because `plugin/abi.c3` was compiled into images that had no cui at all and the
 far side had to cast it back. Nothing is compiled twice any more, so the type
 is the type.

 Brings the layer up on the first call, so an application that wants an interface
 pays for one and one that does not never allocates a buffer.

 @return `The Ui, or null if the layer could not be brought up.`
*>
fn cui::Ui* UiLayer.context(&self, Gpu* gpu, Target* target)
{
	if (catch self.ensure(gpu, target)) return null;
	return self.ui;
}

<*
 Grafts the application's widget tree onto the content floor.

 The script's snapshot and the application's tree are exclusive rather than
 composited: both would claim the same floor and the same pointer, and a HUD
 half-owned by two writers is a question with no good answer. Whichever set last
 is the one mounted, and the debug overlay is above both either way. `set_slot`
 is the one way to have both, and says how.

 `root` is built with the Ui `context` answered. Nothing here takes ownership of
 the widgets behind it — cui already owns every element it built, and unmounting
 returns them to its free-list.

 @param root : `The tree to mount, or null to clear.`
*>
fn void UiLayer.set_root(&self, cui::Element* root)
{
	if (self.ui == null) return;

	// The slot is an element of the tree being replaced, so it goes with it. It
	// goes *first* and by hand rather than through `set_slot`, so that the
	// snapshot below is released while it is still attached to something — this
	// is the withdrawal an application that rebuilds wholesale does not have to
	// make.
	if (self.slot)
	{
		self.slot = null;
		self.slot_generation++;
	}

	// The script's half goes first, and completely: `clear_tree` also drops the
	// `UiNode` records, so a later `three.ui.patch` faults on a missing key
	// rather than editing a tree that is no longer on screen.
	if (self.tree) self.clear_tree();

	self.drop_foreign();

	self.foreign = root;
	if (self.foreign) self.content.append(self.foreign);
	self.ui.request_frame();
}

<*
 Offers a place inside the application's own layout for a script's snapshot, or
 withdraws it.

 The one verb that gets past the last-writer rule above. Without it an application and
 a script are two writers arguing over one floor, so an editor written natively
 can host no scripted panel at all and every `three.ui.set` under it blanks the
 application. With it the two compose: the application keeps the floor, names an
 element of its tree, and a snapshot lands there — laid out by the pane that
 holds it, clipped by it, hit-tested in its order.

 `element` is a `cui::Element*` built with the Ui `context` answered, already in
 the mounted tree. Nothing here takes ownership of it: cui owns every element it
 built, which is the same rule and the same reason as `set_root`.

 ## What the application owes

 One thing: withdraw before the element goes. cui releases a subtree
 children-first, so a widget's own `unmount` fires *after* the snapshot beneath
 it has been recycled — too late to release it properly, though `drop_tree`
 makes it safe. `set_root` withdraws on the application's behalf, which covers
 a rebuild of the whole tree; a pane that comes and goes has to say so itself.

 ## One slot, and the snapshot does not survive it

 One, because the layer keeps exactly one `nodes` table and one `tree`, and a
 second mount point would mean a second of each along with a way for `set` to
 say which it meant. It is the change to make when an application wants two panels,
 and not before.

 Withdrawing clears the snapshot rather than moving it back to the floor: cui has
 no detach that keeps an element alive, so a move is a rebuild either way. The
 script is told by `slot_generation` and re-`set`s — a pane switched away from
 and back is a different element, and its panel is drawn again.

 @param element : `The mount point, or null to withdraw.`
*>
fn void UiLayer.set_slot(&self, cui::Element* element)
{
	if (self.ui == null) return;
	if (element == self.slot) return;

	self.drop_tree();
	self.slot = element;
	self.slot_generation++;
	self.ui.request_frame();
}

<*
 How big the offered mount point came out, in logical points.

 What a script needs to fit a panel to a pane it did not lay out. Zero until the
 element has been through a layout pass, which is one frame after the application
 built it.
*>
fn Vec2 UiLayer.slot_size(&self)
{
	if (self.slot == null) return { 0, 0 };
	return self.slot.size;
}

<*
 Where the offered mount point sits, in the same logical points `slot_size` is in.

 The reason it is reported at all is `three.input.pointer`, which is the window's
 and knows nothing about panes: a script drawing its own controls with
 `three.ui.draw` has to subtract this to hit-test them. Widgets in a snapshot
 never need it — they are laid out by cui and hit-tested by cui.

 cui's `absolute` and so written by the *emit* pass rather than by layout: zero
 until the element has been painted once, which is the same one-frame caveat
 `slot_size` carries and for the same reason.
*>
fn Vec2 UiLayer.slot_origin(&self)
{
	if (self.slot == null) return { 0, 0 };
	return self.slot.absolute;
}

<*
 The live node a key names, or null.

 Linear, and deliberately: a snapshot is tens of nodes, the scan runs on a
 `patch` or a click rather than per frame, and an index would be one more thing
 to keep in step with a rebuild.
*>
fn UiNode* UiLayer.find(&self, String key)
{
	if (key.len == 0) return null;
	foreach (i, node : self.nodes)
	{
		if (node.key && node.key.str_view() == key) return &self.nodes[i];
	}
	return null;
}

<*
 The live node a key names, if it is also the right kind.

 The kind has to match for a carry-over to be sound: a `slider` renamed into a
 `checkbox` under the same key is a different control, and handing it the old
 one's value would be a number appearing in a tick box.
*>
fn UiNode* UiLayer.carry(&self, String key, UiNodeKind kind)
{
	UiNode* found = self.find(key);
	if (found == null || found.kind != kind) return null;
	return found;
}

// The palette the built-in widgets already use, named here because a snapshot
// that styles one field of a control must not lose the other ten to a zeroed
// struct — cui's style structs are all-or-nothing and `resolved()` is what makes
// them so. Starting from these and overriding what the snapshot named is what
// gives a script partial styling at all.
const cui::Color UI_SURFACE = { 0.20, 0.22, 0.28, 1.0 };
const cui::Color UI_HOVER   = { 0.28, 0.31, 0.40, 1.0 };
const cui::Color UI_ACCENT  = { 0.95, 0.60, 0.20, 1.0 };
const cui::Color UI_TEXT    = { 0.92, 0.93, 0.95, 1.0 };

// A colour is "named" when its alpha is above zero. Fully transparent is not a
// colour anybody draws with, and it saves a `has_` flag per colour on a struct
// that already has five.
fn cui::Color ui_color(Vec4 color, cui::Color fallback) @local
{
	return color.w > 0 ? (cui::Color)color : fallback;
}

<*
 Adds one node to the build, under `parent`.

 Pre-order: a parent is pushed before its children and answers with the index
 they name. Elements are created detached and grafted at `commit_tree`, so a
 build that fails halfway has changed nothing anybody can see.

 @param spec : `The node. Strings on it are borrowed for the call and copied here.`
 @param parent : `The index this node hangs under, or -1 for the tree's own root.`
 @return `The index of the new node, for its children to name.`
 @return? UI_NO_TREE : `No build is open — begin_tree first.`
 @return? UI_BAD_PARENT : `The parent index names no node in this build, or a second root was pushed.`
*>
fn uint? UiLayer.push_node(&self, UiNodeSpec spec, int parent)
{
	if (!self.open) return UI_NO_TREE~;
	if (parent >= 0 && (sz)parent >= self.building.len()) return UI_BAD_PARENT~;
	if (parent < 0 && self.pending != null) return UI_BAD_PARENT~;

	uint index = (uint)self.building.len();

	// What a rebuild would otherwise destroy, taken off the live node with the
	// same key and kind. Only the fields the snapshot left unsaid: a script that
	// writes `value: 0.5` means it, and one that omits it means "leave what the
	// drag left there".
	String carried;
	String browsing;
	UiNode* prior = self.carry(spec.key, spec.kind);
	bool keep_open;
	Vec2 dragged_to;
	bool dragged;
	if (prior != null && prior.element != null)
	{
		switch (spec.kind)
		{
			case SLIDER:
				if (!spec.has_value) spec.value = prior.element.widget_as(cui::widgets::Slider).value;
			case DRAG_FLOAT:
				if (!spec.has_value) spec.value = prior.element.widget_as(cui::widgets::DragFloat).value;
			case CHECKBOX:
				if (!spec.has_checked) spec.checked = prior.element.widget_as(cui::widgets::Checkbox).checked;
			case SCROLL:
				if (!spec.has_offset) spec.offset = prior.element.widget_as(cui::widgets::Scroll).scroll_offset;
			case SELECT:
				cui::widgets::Select* was = prior.element.widget_as(cui::widgets::Select);
				if (!spec.has_selected) spec.selected = was.selected;
				keep_open = was.open;
			case TREE:
				if (!spec.has_selected) spec.selected = prior.element.widget_as(cui::widgets::Tree).selected;
			case TEXTFIELD:
				if (!spec.has_text) carried = prior.element.widget_as(cui::widgets::TextField).value();
			case CONFIRM_DIALOG:
				// Whether a question is up is the one thing about a confirmation
				// the user decides, so it carries like a scroll offset does: a
				// snapshot that names `open` means it, and one that does not
				// leaves the answer the user has not given yet on screen.
				if (!spec.has_checked)
				{
					spec.checked = prior.element
						.widget_as(cui::widgets::ConfirmDialog)
						.asking(prior.element);
				}
			case FILE_BROWSER:
				// Where the user has walked to, which is the browser's whole
				// state: without this, a panel that re-renders for any other
				// reason snaps the listing back to wherever it opened.
				browsing = prior.element.widget_as(cui::widgets::FileBrowser).directory.str_view();
			case DIALOG:
				cui::widgets::Dialog* shown = prior.element.widget_as(cui::widgets::Dialog);
				// Whether the panel is up, carried for the reason a
				// confirmation's is: a re-render provoked by something else
				// entirely must not close a dialog the snapshot said nothing
				// about, and the user is the one who decides it is finished with.
				if (!spec.has_checked) spec.checked = shown.open;
				// And where it was dragged to. There is no snapshot field for a
				// dialog's position — cui centres it until somebody moves it —
				// so this can contradict nothing the script said, and without it
				// every rebuild snaps a moved panel back into the middle.
				dragged_to = shown.at;
				dragged = shown.placed;
			case NODE_GRAPH:
				// Where the user panned and zoomed to, unless the snapshot says.
				if (!spec.has_view)
				{
					cui::View2D was = prior.element.widget_as(cui::widgets::NodeGraph).view;
					spec.pan = was.pan;
					spec.zoom = was.zoom;
				}
			case CONTEXT_MENU:
				// An open menu stays open, where it was, across a rebuild.
				cui::widgets::ContextMenu* menu = prior.element.widget_as(cui::widgets::ContextMenu);
				if (!spec.has_checked)
				{
					spec.checked = menu.open;
					spec.margin = menu.at;
				}
			default:
				break;
		}
	}

	UiNode node;
	node.kind = spec.kind;
	node.owned.init(mem, 0);
	node.listed.init(mem, 0);
	node.options.init(mem, 0);
	node.rows.init(mem, 0);
	node.ops.init(mem, 0);
	node.menus.init(mem, 0);
	node.items.init(mem, 0);
	node.graph_nodes.init(mem, 0);
	node.graph_ports.init(mem, 0);
	node.graph_wires.init(mem, 0);
	node.graph_groups.init(mem, 0);
	node.entries.init(mem, 0);
	if (spec.key.len > 0)
	{
		node.key.init(mem, spec.key.len);
		node.key.append(spec.key);
	}
	self.building.push(node);
	UiNode* held = &self.building[index];

	// Every string a widget borrows, copied before the widget exists.
	String text    = spec.text.len > 0 ? held.keep(spec.text) : "";
	String suffix  = spec.suffix.len > 0 ? held.keep(spec.suffix) : "";
	String title   = spec.title.len > 0 ? held.keep(spec.title) : "";
	String confirm = spec.confirm_label.len > 0 ? held.keep(spec.confirm_label) : "";
	String decline = spec.decline_label.len > 0 ? held.keep(spec.decline_label) : "";
	if (spec.kind == UiNodeKind.TEXTFIELD && !spec.has_text && carried.len > 0) carried = held.keep(carried);

	// The confinement outlives the call the same way a label does, because it is
	// read from a widget callback on some later frame — see `ui_file_directory`.
	if (spec.kind == UiNodeKind.FILE_BROWSER)
	{
		// Trailing separators come off first: a listing is written without one
		// (`FileBrowser.go_to` trims what it is given), so a root that kept its
		// slash would contain nothing at all — see `ui_file_directory`.
		String confined = spec.root;
		while (confined.len > 1 && confined[^1] == '/') confined = confined[..^2];
		if (confined.len > 0) held.root = held.keep(confined);
		if (spec.scheme.len > 0) held.scheme = held.keep(spec.scheme);
		// Where the browser opens: what the user was last looking at if this is a
		// rebuild of one, and what the snapshot asked for otherwise. Confined
		// either way, so a carried directory from a snapshot whose root has since
		// changed cannot outlive the rule that let it in.
		if (browsing.len > 0 && ui_inside(browsing, held.root)) text = held.keep(browsing);
		// A confined browser always opens inside its root: `FileBrowser.mount`
		// falls back to the *working directory* for an empty start, and a game's
		// working directory is wherever somebody typed the command.
		if (text.len == 0) text = held.root;
	}

	cui::widgets::MainAlign main   = cui::widgets::MainAlign::from_ordinal(spec.main_align > 3 ? 0 : (usz)spec.main_align);
	cui::widgets::CrossAlign cross = cui::widgets::CrossAlign::from_ordinal(
		spec.cross_align > 2 ? 0 : (usz)spec.cross_align
	);
	cui::widgets::CrossAlign anchor_h = cui::widgets::CrossAlign::from_ordinal(
		spec.anchor_h > 2 ? 0 : (usz)spec.anchor_h
	);
	cui::widgets::CrossAlign anchor_v = cui::widgets::CrossAlign::from_ordinal(
		spec.anchor_v > 2 ? 0 : (usz)spec.anchor_v
	);

	cui::RectStyle surface = {
		.color = (cui::Color)spec.color,
		.border_color = (cui::Color)spec.border_color,
		.border_width = spec.border_width,
		.border_radius = spec.radii,
	};
	cui::TextStyle label_style = {
		.font = spec.font,
		.size = spec.text_size,
		.color = ui_color(spec.text_color, self.has_theme ? self.theme.text : UI_TEXT),
	};
	cui::widgets::Theme* active_theme = self.has_theme ? &self.theme : null;

	cui::Element* element;
	switch (spec.kind)
	{
		case COLUMN:
			element = self.ui.@node(
				(cui::widgets::Column){ .gap = spec.gap, .size = spec.size, .main_align = main, .cross_align = cross }
			);
		case ROW:
			element = self.ui.@node(
				(cui::widgets::Row){ .gap = spec.gap, .size = spec.size, .main_align = main, .cross_align = cross }
			);
		case STACK:
			if (spec.wrap)
			{
				element = self.ui.@node((UiWrap){ .size = spec.size });
			}
			else
			{
				element = self.ui.@node((cui::widgets::Stack){ .size = spec.size });
			}
		case PADDING:
			element = self.ui.@node(
				(cui::widgets::Padding){
					.insets = {
						.left = spec.insets.x,
						.top = spec.insets.y,
						.right = spec.insets.z,
						.bottom = spec.insets.w,
					},
				}
			);
		case GRID:
			element = self.ui.@node(
				(cui::widgets::Grid){ .cell = spec.cell, .gap_x = spec.gap, .gap_y = spec.gap_y, .size = spec.size }
			);
		case CLIP:
			element = self.ui.@node((cui::widgets::Clip){ .radii = spec.radii });
		case ANCHORED:
			element = self.ui.@node(
				(cui::widgets::Anchored){ .h = anchor_h, .v = anchor_v, .margin = spec.margin }
			);
		case SCROLL:
			element = self.ui.@node(
				(cui::widgets::Scroll){
					.size = spec.size,
					.scroll_offset = spec.offset,
					.step = spec.step,
					.radii = spec.radii,
					.thumb_color = (cui::Color)spec.accent,
				}
			);
		case RECT:
			element = self.ui.@node((cui::widgets::Rectangle){ .size = spec.size, .style = surface });
		case LABEL:
			element = self.ui.@node(
				(cui::widgets::Label){
					.text = text,
					.font = spec.font,
					.size = spec.text_size,
					.color = ui_color(spec.color, self.has_theme ? self.theme.text : UI_TEXT),
				}
			);
		case DRAW:
			element = self.ui.@node(
				(UiPainting){
					.size = spec.size,
					.node = index,
					.clickable = spec.on_click,
					.hoverable = spec.on_hover,
					.pointing = spec.on_pointer,
					.blocking = spec.solid,
				}
			);
		case BUTTON:
			cui::RectStyle btn_surf = surface;
			if (self.has_theme && spec.radii.x == 0 && spec.radii.y == 0 && spec.radii.z == 0 && spec.radii.w == 0)
			{
				btn_surf.border_radius = self.theme.radii();
			}
			element = self.ui.@node(
				(cui::widgets::Button){
					.size = spec.size,
					.style = { ...btn_surf, .color = ui_color(spec.color, self.has_theme ? self.theme.control : UI_SURFACE) },
					.hover_style = { ...btn_surf, .color = ui_color(spec.hover_color, self.has_theme ? self.theme.hover : UI_HOVER) },
					.press_style = { ...btn_surf, .color = ui_color(spec.press_color, self.has_theme ? self.theme.accent : UI_ACCENT) },
					.on_click = spec.on_click ? &ui_click : null,
					.label = text,
					.label_style = label_style,
				}
			);
		case CHECKBOX:
			cui::widgets::CheckboxStyle cb_base = self.has_theme ? self.theme.checkbox_style() : cui::widgets::DEFAULT_CHECKBOX_STYLE;
			element = self.ui.@node(
				(cui::widgets::Checkbox){
					.label = text,
					.checked = spec.checked,
					.size = spec.size,
					.on_change = spec.on_change ? &ui_toggle : null,
					.style = {
						...cb_base,
						.color = ui_color(spec.color, cb_base.color),
						.hover_color = ui_color(spec.hover_color, cb_base.hover_color),
						.checked_color = ui_color(spec.accent, cb_base.checked_color),
						.text_color = ui_color(spec.text_color, cb_base.text_color),
						.font = spec.font,
						.text_size = spec.text_size > 0
							? spec.text_size
							: cb_base.text_size,
						// The box grows and shrinks with the text, so a small
						// label does not sit beside a full-size square.
						.box = cb_base.box * ui_text_scale(spec.text_size, cb_base.text_size),
						.gap = cb_base.gap * ui_text_scale(spec.text_size, cb_base.text_size),
					},
				}
			);
		case SLIDER:
			cui::widgets::SliderStyle sl_base = self.has_theme ? self.theme.slider_style() : cui::widgets::DEFAULT_SLIDER_STYLE;
			element = self.ui.@node(
				(cui::widgets::Slider){
					.label = text,
					.suffix = suffix,
					.value = spec.value,
					.min = spec.min,
					.max = spec.max,
					.step = spec.step,
					.curve = spec.curve,
					.decimals = spec.decimals,
					.disabled = spec.disabled,
					.size = spec.size,
					.on_change = spec.on_change ? &ui_slide : null,
					.on_commit = spec.on_commit ? &ui_commit : null,
					.style = {
						...sl_base,
						.track = ui_color(spec.color, sl_base.track),
						.fill = ui_color(spec.accent, sl_base.fill),
						.hover_fill = ui_color(spec.hover_color, sl_base.hover_fill),
						.label_color = ui_color(spec.text_color, sl_base.label_color),
						.font = spec.font,
						.text_size = spec.text_size > 0
							? spec.text_size
							: sl_base.text_size,
					},
				}
			);
		case SELECT:
			element = self.ui.@node(
				(cui::widgets::Select){
					.selected = spec.selected,
					.width = spec.size.x,
					.open = keep_open,
					.on_change = spec.on_change ? &ui_pick : null,
					.style = ui_select_style(spec.text_size, active_theme),
				}
			);
		case TREE:
			cui::widgets::TreeStyle base = self.has_theme ? self.theme.tree_style() : cui::widgets::DEFAULT_TREE_STYLE;
			UiTreeStyle ts = spec.tree_style;
			element = self.ui.@node(
				(cui::widgets::Tree){
					.selected = spec.selected,
					.on_select = spec.on_select ? &ui_row_select : null,
					.on_pick = spec.on_select ? &ui_row_pick : null,
					.on_toggle = spec.on_toggle ? &ui_row_toggle : null,
					.on_row_toggle = spec.on_row_toggle ? &ui_row_switch : null,
					.on_context = spec.on_row_context ? &ui_row_context : null,
					.icons = self.icon_table[:self.icon_count],
					.style = {
						...base,
						.text = ui_color(spec.text_color, base.text),
						.selected = ui_color(spec.accent, base.selected),
						.hover = ui_color(spec.hover_color, base.hover),
						.text_size = spec.text_size > 0 ? spec.text_size : base.text_size,
						.row_height = ts.row_height > 0 ? ts.row_height : base.row_height,
						.indent = ts.indent > 0 ? ts.indent : base.indent,
						.padding = ts.padding > 0 ? ts.padding : base.padding,
						.icon_size = ts.icon_size,
						.toggle_width = ts.toggle_width,
						.guide = (Color)ts.guide,
						.alternate = (Color)ts.alternate,
						.highlighted = (Color)ts.highlighted,
						.trailing = ui_color(ts.trailing, base.trailing),
						.mark = ui_color(ts.mark, base.mark),
						.selected_text = ui_color(ts.selected_text, base.selected_text),
					},
				}
			);
		case TEXTFIELD:
			cui::widgets::TextFieldStyle tf_base = self.has_theme ? self.theme.text_field_style() : cui::widgets::DEFAULT_TEXT_FIELD_STYLE;
			element = self.ui.@node(
				(cui::widgets::TextField){
					.placeholder = suffix,
					.width = spec.size.x,
					.multiline = spec.multiline,
					.height = spec.multiline ? spec.size.y : 0,
					.on_change = spec.on_change ? &ui_typed : null,
					.on_submit = spec.on_submit ? &ui_submit : null,
					.style = {
						...tf_base,
						.background = ui_color(spec.color, tf_base.background),
						.border = ui_color(spec.border_color, tf_base.border),
						.border_focused = ui_color(spec.accent, tf_base.border_focused),
						.text = ui_color(spec.text_color, tf_base.text),
						.text_size = spec.text_size > 0
							? spec.text_size
							: tf_base.text_size,
						// Padding in proportion to the text, so a field drawn
						// small (a zoomed-out node) is a smaller field and not
						// small text in a full-size box.
						.padding = tf_base.padding
							* ui_text_scale(spec.text_size, tf_base.text_size),
					},
				}
			);
		case CONFIRM_DIALOG:
			cui::widgets::DialogStyle cd_base = self.has_theme ? self.theme.dialog_style() : cui::widgets::DEFAULT_DIALOG_STYLE;
			cui::widgets::ConfirmButtonStyle cb_btn = self.has_theme ? self.theme.confirm_button_style() : cui::widgets::DEFAULT_CONFIRM_BUTTONS;
			element = self.ui.@node(
				(cui::widgets::ConfirmDialog){
					.title = title,
					.confirm_label = confirm,
					.decline_label = decline,
					.style = {
						...cd_base,
						.panel_color = ui_color(spec.color, cd_base.panel_color),
						.panel_border = ui_color(spec.border_color, cd_base.panel_border),
						.text_color = ui_color(spec.text_color, cd_base.text_color),
						.font = spec.font,
						.text_size = spec.text_size > 0
							? spec.text_size
							: cd_base.text_size,
					},
					.buttons = {
						...cb_btn,
						.accent = ui_color(spec.accent, cb_btn.accent),
						.hover = ui_color(spec.hover_color, cb_btn.hover),
						.press = ui_color(spec.press_color, cb_btn.press),
						.font = spec.font,
					},
				}
			);
		case MENU:
			cui::widgets::MenuStyle mn_base = self.has_theme ? self.theme.menu_style() : cui::widgets::DEFAULT_MENU_STYLE;
			element = self.ui.@node(
				(cui::widgets::MenuBar){
					.style = {
						...mn_base,
						.bar_color = ui_color(spec.color, mn_base.bar_color),
						.panel_color = ui_color(spec.color, mn_base.panel_color),
						.bar_border = ui_color(spec.border_color, mn_base.bar_border),
						.panel_border = ui_color(spec.border_color, mn_base.panel_border),
						.hover_color = ui_color(spec.hover_color, mn_base.hover_color),
						.open_color = ui_color(spec.accent, mn_base.open_color),
						.text_color = ui_color(spec.text_color, mn_base.text_color),
						.font = spec.font,
						.text_size = spec.text_size > 0
							? spec.text_size
							: mn_base.text_size,
						.bar_height = spec.size.y > 0 ? spec.size.y : mn_base.bar_height,
					},
				}
			);
		case DIALOG:
			cui::widgets::DialogStyle dlg_base = self.has_theme ? self.theme.dialog_style() : cui::widgets::DEFAULT_DIALOG_STYLE;
			held.content = self.ui.@node(
				(cui::widgets::Column){
					.gap = spec.gap,
					.size = spec.size,
					.main_align = main,
					.cross_align = cross,
				}
			);
			held.content.ignores_pointer = true;

			element = self.ui.@node(
				(cui::widgets::Dialog){
					.title = title,
					.content = held.content,
					.modal = spec.modal,
					.close_outside = spec.close_outside,
					.at = dragged_to,
					.placed = dragged,
					.on_close = &ui_dialog_close,
					.style = {
						...dlg_base,
						.panel_color = ui_color(spec.color, dlg_base.panel_color),
						.panel_border = ui_color(spec.border_color, dlg_base.panel_border),
						.title_color = ui_color(spec.accent, dlg_base.title_color),
						.text_color = ui_color(spec.text_color, dlg_base.text_color),
						.hover_color = ui_color(spec.hover_color, dlg_base.hover_color),
						.scrim_color = ui_color(spec.press_color, dlg_base.scrim_color),
						.font = spec.font,
						.text_size = spec.text_size > 0
							? spec.text_size
							: dlg_base.text_size,
					},
				}
			);
			element.raised = spec.modal;
		case FILE_BROWSER:
			cui::widgets::FileBrowserStyle fb_base = self.has_theme ? self.theme.file_browser_style() : cui::widgets::DEFAULT_FILE_BROWSER_STYLE;
			element = self.ui.@node(
				(cui::widgets::FileBrowser){
					.start = text,
					.on_choose = spec.on_choose ? &ui_file_choose : null,
					.on_select = spec.on_select ? &ui_file_select : null,
					.on_directory = &ui_file_directory,
					.style = {
						...fb_base,
						.text = ui_color(spec.text_color, fb_base.text),
						.selected = ui_color(spec.accent, fb_base.selected),
						.hover = ui_color(spec.hover_color, fb_base.hover),
						.text_size = spec.text_size > 0
							? spec.text_size
							: fb_base.text_size,
					},
				}
			);
		case NODE_GRAPH:
			element = self.ui.@node(
				(cui::widgets::NodeGraph){
					.size = spec.size,
					.view = { .pan = spec.pan, .zoom = spec.zoom },
					.style = ui_graph_style(spec, active_theme),
					.on_select = spec.on_graph ? &ui_graph_select : null,
					.on_box = spec.on_graph ? &ui_graph_box : null,
					.on_move = spec.on_graph ? &ui_graph_move : null,
					.can_connect = spec.on_query ? &ui_graph_can_connect : null,
					.on_connect = spec.on_graph ? &ui_graph_connect : null,
					.on_disconnect = spec.on_graph ? &ui_graph_disconnect : null,
					.on_wire_select = spec.on_graph ? &ui_graph_wire_select : null,
					.on_wire_dropped = spec.on_graph ? &ui_graph_wire_dropped : null,
					.on_context = spec.on_graph ? &ui_graph_context : null,
					.on_command = spec.on_graph ? &ui_graph_command : null,
					.on_add_request = spec.on_graph ? &ui_graph_add : null,
					.on_collapse = spec.graph_collapse ? &ui_graph_collapse : null,
					.on_group_move = spec.graph_group_move ? &ui_graph_group_move : null,
					.on_group_select = spec.graph_group_select ? &ui_graph_group_select : null,
					.on_view = spec.on_view ? &ui_graph_view : null,
				}
			);
		case NODE_CARD:
			element = self.ui.@node((cui::widgets::NodeCard){ .node = spec.selected });
		case PORT_ROW:
			element = self.ui.@node((cui::widgets::PortRow){ .port = spec.selected });
		case CONTEXT_MENU:
			element = self.ui.@node(
				(cui::widgets::ContextMenu){
					.searchable = spec.searchable,
					.placeholder = suffix,
					.width = spec.size.x,
					.max_height = spec.size.y,
					.style = ui_select_style(spec.text_size, active_theme),
					.on_choose = spec.on_choose ? &ui_menu_choose : null,
					.on_dismiss = spec.on_dismiss ? &ui_menu_dismiss : null,
				}
			);
		case TOOLTIP:
			element = self.ui.@node((cui::widgets::Tooltip){ .text = text, .hint = suffix });
		case DRAG_FLOAT:
			cui::widgets::DragFloatStyle df_base = self.has_theme ? self.theme.drag_float_style() : cui::widgets::DEFAULT_DRAG_FLOAT_STYLE;
			float df_k = ui_text_scale(spec.text_size, df_base.text_size);
			element = self.ui.@node(
				(cui::widgets::DragFloat){
					.label = text,
					.suffix = suffix,
					.accent = (cui::Color)spec.accent,
					.value = spec.value,
					.min = spec.min,
					.max = spec.max,
					.speed = spec.speed,
					.step = spec.step,
					.decimals = spec.decimals,
					.disabled = spec.disabled,
					.size = spec.size,
					.on_change_elem = spec.on_change ? &ui_drag_float_change : null,
					.on_commit_elem = spec.on_commit ? &ui_drag_float_commit : null,
					.style = {
						...df_base,
						.background = ui_color(spec.color, df_base.background),
						.border = ui_color(spec.border_color, df_base.border),
						.border_focused = ui_color(spec.accent, df_base.border_focused),
						.text = ui_color(spec.text_color, df_base.text),
						.font = spec.font,
						.text_size = spec.text_size > 0 ? spec.text_size : df_base.text_size,
						.height = df_base.height * df_k,
						.pad_x = df_base.pad_x * df_k,
					},
				}
			);
	}

	// Decoration is transparent to the pointer, and it has to be opt-out rather
	// than opt-in: cui hit-tests the deepest rect containing the point whether or
	// not its widget handles anything, so a caption or a panel background over
	// the viewport would otherwise be a dead zone that also takes the cursor
	// shape down with it. `solid` is the modal scrim's way back in.
	if (!spec.kind.interactive() && !spec.solid) element.ignores_pointer = true;

	// A text field starts with whatever the snapshot said, or with whatever was
	// in the one this replaced. `set_text` rather than the literal because the
	// widget creates its own DString in `mount` and would then own two.
	if (spec.kind == UiNodeKind.TEXTFIELD)
	{
		String start = spec.has_text ? text : carried;
		if (start.len > 0) element.widget_as(cui::widgets::TextField).set_text(element, start);
	}

	// A question goes up through `ask` rather than through fields, because `ask`
	// is where the sentence is copied into the widget's own buffer and where the
	// two answers are attached — the whole reason `ConfirmDialog` exists is that
	// the message is decided when the question is asked. It is safe on an element
	// with no children, which is every element at this point: it records the
	// request and asks for a build, the path a hand-written one takes on its
	// first frame.
	//
	// Asked and then withdrawn when the snapshot says the question is down,
	// rather than skipped: that loads the sentence and both callbacks without
	// showing anything, so `patch({ open: true })` later has something to put up
	// and somewhere to send the answer. Withdrawing before the first build runs
	// neither callback — there is no panel yet to close.
	if (spec.kind == UiNodeKind.CONFIRM_DIALOG)
	{
		cui::widgets::ConfirmDialog* dialog = element.widget_as(cui::widgets::ConfirmDialog);
		dialog.ask(
			element,
			text,
			spec.on_confirm ? &ui_confirm : null,
			spec.on_dismiss ? &ui_decline : null
		);
		if (!spec.checked) dialog.withdraw(element);
	}

	// A `dialog` goes up through `set_open` rather than through the field, and
	// the difference is the keyboard: opening focuses the panel, which is what
	// puts ESC within reach of somebody who has not clicked in it yet. Closed is
	// the constructed state, so this runs on the way up only and never fires the
	// close callback on the way past.
	if (spec.kind == UiNodeKind.DIALOG && spec.checked)
	{
		element.widget_as(cui::widgets::Dialog).set_open(element, true);
	}

	// Opened through `open_at`, which is where the highlight and the search
	// are reset and the keyboard is taken.
	if (spec.kind == UiNodeKind.CONTEXT_MENU && spec.checked)
	{
		element.widget_as(cui::widgets::ContextMenu).open_at(element, spec.margin);
	}

	self.building[index].element = element;
	if (parent >= 0)
	{
		// Into the parent's BODY where it has one, which is a `dialog` and
		// nothing else: a composite is built with exactly the one node its
		// `build` returned, so a dialog's children cannot hang off its own
		// element and hang off the element cui borrows instead.
		UiNode* above = &self.building[parent];
		cui::Element* into = above.content != null ? above.content : above.element;
		into.append(element);
	}
	else
	{
		self.pending = element;
	}

	// The keyboard follows the key across a rebuild. Without this, typing stops
	// dead the first time a HUD calls `set` — `Ui.release` hands focus to the
	// parent, which is a container that does not read keys.
	if (prior != null && prior.element != null && self.ui.focused == prior.element)
	{
		self.pending_focus = (int)index;
	}

	return index;
}

<*
 One option of a `select`, in order — and one mask pattern of a `fileBrowser`,
 which wants the same thing: a borrowed `String[]` the snapshot fills in.

 Separate from the node because a widget borrows the array and the list has to
 stop growing before anything may point at it — `repoint` is where that happens.

 @param node : `The index push_node answered with.`
*>
fn void UiLayer.push_option(&self, uint node, String label)
{
	UiNode* held = self.at(node);
	if (held == null) return;
	held.options.push(held.keep_listed(label));
}

<*
 One title on a `menu` bar, in order. Its entries follow it.

 @param node : `The index push_node answered with.`
*>
fn void UiLayer.push_menu(&self, uint node, String title)
{
	UiNode* held = self.at(node);
	if (held == null) return;
	held.menus.push({ .title = held.keep_listed(title) });
}

<*
 One entry under the last title pushed.

 `MenuQuery` — the callback cui polls for an item's checked and disabled state
 each time its dropdown opens — deliberately does not cross. It exists so a check
 mark set by a keyboard shortcut is right without anyone pushing an update into
 the menu data, and a JavaScript panel is the case where there IS somebody
 pushing: it re-renders from its own state and the snapshot carries the answer.
 A function pointer that had to reach back into the interpreter to be asked a
 question mid-layout would be the one callback here that is not a *report* of
 something that happened.

 `on_select` is attached to every entry rather than only to a bar whose script
 asked for one. cui puts that function on the item and not on the bar, so making
 it conditional would mean pushing the node's handler set down into every entry;
 the listener already drops an event nobody is holding a handler for, and a
 chosen item closes its menu either way.

 @param node : `The index push_node answered with. Ignored before the first push_menu.`
 @param shortcut : `Drawn right-aligned and dim. A reminder only — nothing here binds a key.`
 @param separator : `A divider. Every other field of the entry is ignored, cui's own rule.`
*>
fn void UiLayer.push_menu_item(
	&self, uint node, String label, String shortcut, bool checked, bool disabled, bool separator
)
{
	UiNode* held = self.at(node);
	if (held == null || held.menus.len() == 0) return;

	held.items.push(
		{
			.label = separator ? "" : held.keep_listed(label),
			.shortcut = separator || shortcut.len == 0 ? "" : held.keep_listed(shortcut),
			.on_select = separator ? null : &ui_menu_pick,
			.checked = checked,
			.disabled = disabled,
			.separator = separator,
		}
	);

	// The run this entry belongs to, written as a slice of the list *as it
	// stands*. The pointer is stale the moment the list grows again and `repoint`
	// replaces it; the length is the part that is being recorded, and it is
	// recorded here because this is the only place that knows which title is
	// still open.
	sz last = held.menus.len() - 1;
	usz count = held.menus[last].items.len + 1;
	held.menus[last].items = held.items.array_view()[(usz)held.items.len() - count..];
}

// How many icons a `tree` can name, the built-in set included.
const usz TREE_ICON_MAX = 256;

<*
 Adds an icon to the table `tree` rows name by number and answers its number, or
 0 when the table is full. The strings are copied: the icon atlas keys on them
 for as long as the Ui lives, which is longer than the script string they came
 from.

 @param off : `Drawn in place of svg for a switch that is off. Empty for none.`
*>
fn ushort UiLayer.add_tree_icon(&self, String svg, Vec4 color, Vec4 dim, String off)
{
	if (self.icon_count >= TREE_ICON_MAX) return 0;
	self.icon_table[self.icon_count++] = {
		.svg = svg.copy(mem),
		.color = (Color)color,
		.dim = (Color)dim,
		.svg_off = off.len > 0 ? off.copy(mem) : "",
	};
	return (ushort)self.icon_count;
}

<*
 The outliner set, numbered 1 to 8 in this order — `js/prelude/ui.js` names them
 by the same list: scene, model, mesh, skeleton, light, camera, eye, eye_shut.
 The eye is one icon with its shut form as `svg_off`, so a toggle that is off
 draws the other; `eye_shut` stays addressable on its own for a plain row.
*>
fn void UiLayer.register_tree_icons(&self)
{
	Vec4 dim = { 0.40, 0.42, 0.50, 1.0 };
	self.icon_count = 0;
	self.add_tree_icon(cui::icons::TREE_SCENE, { 0.62, 0.65, 0.72, 1 }, dim, "");
	self.add_tree_icon(cui::icons::TREE_MODEL, { 0.95, 0.60, 0.20, 1 }, dim, "");
	self.add_tree_icon(cui::icons::TREE_MESH, { 0.40, 0.80, 0.70, 1 }, dim, "");
	self.add_tree_icon(cui::icons::TREE_SKELETON, { 0.90, 0.90, 0.95, 1 }, dim, "");
	self.add_tree_icon(cui::icons::TREE_LIGHT, { 0.95, 0.82, 0.35, 1 }, dim, "");
	self.add_tree_icon(cui::icons::TREE_CAMERA, { 0.55, 0.65, 0.95, 1 }, dim, "");
	self.add_tree_icon(cui::icons::TREE_EYE, { 0.92, 0.93, 0.95, 1 }, dim, cui::icons::TREE_EYE_SHUT);
	self.add_tree_icon(cui::icons::TREE_EYE_SHUT, dim, dim, "");
}

<*
 One row of a `tree`, in order.

 @param node : `The index push_node answered with.`
 @param trailing : `Drawn right-aligned, and skipped when empty — a count beside a category.`
 @param depth : `Indent level. Nothing is hidden by expanded; it only points the disclosure mark.`
*>
fn void UiLayer.push_row(
	&self,
	uint node,
	String label,
	String trailing,
	usz depth,
	bool expandable,
	bool expanded,
	ushort icon = 0,
	bool highlighted = false,
	cui::widgets::TreeToggle[cui::widgets::TREE_TOGGLES] toggles = {})
{
	UiNode* held = self.at(node);
	if (held == null) return;
	String kept_label    = held.keep_listed(label);
	String kept_trailing = trailing.len > 0 ? held.keep_listed(trailing) : "";
	held.rows.push(
		{
			.label = kept_label,
			.trailing = kept_trailing,
			.depth = depth,
			.expandable = expandable,
			.expanded = expanded,
			.icon = icon,
			.highlighted = highlighted,
			.toggles = toggles,
		}
	);
}

<*
 One drawing of a `draw` node, in paint order.

 The text is copied here for the same reason every other string is: a `Painter`
 call happens at paint time, long after the script string that named it is
 gone. Sizes are clamped rather than refused — `Painter.rect` has a contract
 against a negative one, and any build but `--safe=no` would turn a script's typo
 into a panic in the renderer.

 @param node : `The index push_node answered with.`
*>
fn void UiLayer.push_op(&self, uint node, UiOp op)
{
	UiNode* held = self.at(node);
	if (held == null) return;
	if (op.text.len > 0) op.text = held.keep_listed(op.text);
	op.to.x = math::max(op.to.x, 0.0f);
	op.to.y = math::max(op.to.y, 0.0f);
	op.radius = math::max(op.radius, 0.0f);
	op.thickness = math::max(op.thickness, 0.0f);
	op.blur = math::max(op.blur, 0.0f);
	// A handle indexes this layer's sampler array, and a panel's layer is not the
	// overlay's: a picture from another layer is drawn as nothing rather than as
	// whatever lies past the end of the array.
	if (op.kind == UiOpKind.IMAGE && !self.owns_texture(op.texture)) op.texture = 0;
	held.ops.push(op);
}

<*
 One node of a `nodeGraph`, in index order — the index wires and cards name it
 by. Its strings are copied like a row's.

 @param node : `The index push_node answered with.`
*>
fn void UiLayer.push_graph_node(&self, uint node, UiGraphNode entry)
{
	UiNode* held = self.at(node);
	if (held == null) return;
	held.graph_nodes.push({
		.pos = entry.pos,
		.width = entry.width,
		.title = entry.title.len > 0 ? held.keep_listed(entry.title) : "",
		.tag = entry.tag.len > 0 ? held.keep_listed(entry.tag) : "",
		.header = (cui::Color)entry.header,
		.flags = {
			.selected = (entry.flags & 1) != 0,
			.error = (entry.flags & 2) != 0,
			.running = (entry.flags & 4) != 0,
			.muted = (entry.flags & 8) != 0,
			.collapsed = (entry.flags & 16) != 0,
		},
		.progress = entry.progress,
	});
}

<*
 One port of a `nodeGraph`, in index order. A port naming a node that is not
 there is dropped by the widget, not refused here.

 @param node : `The index push_node answered with.`
*>
fn void UiLayer.push_graph_port(&self, uint node, UiGraphPort entry)
{
	UiNode* held = self.at(node);
	if (held == null) return;
	held.graph_ports.push({
		.node = entry.node,
		.output = entry.output,
		.label = entry.label.len > 0 ? held.keep_listed(entry.label) : "",
		.color = (cui::Color)entry.color,
		.shape = entry.square ? cui::widgets::PortShape.SQUARE : cui::widgets::PortShape.CIRCLE,
		.hollow = entry.hollow,
	});
}

<*
 One wire of a `nodeGraph`.

 @param node : `The index push_node answered with.`
*>
fn void UiLayer.push_graph_wire(&self, uint node, UiGraphWire entry)
{
	UiNode* held = self.at(node);
	if (held == null) return;
	held.graph_wires.push({ .from = entry.from, .to = entry.to, .color = (cui::Color)entry.color, .selected = entry.selected });
}

<*
 One backdrop group of a `nodeGraph`.

 @param node : `The index push_node answered with.`
*>
fn void UiLayer.push_graph_group(&self, uint node, UiGraphGroup entry)
{
	UiNode* held = self.at(node);
	if (held == null) return;
	held.graph_groups.push({
		.pos = entry.pos,
		.size = entry.size,
		.title = entry.title.len > 0 ? held.keep_listed(entry.title) : "",
		.color = (cui::Color)entry.color,
		.selected = entry.selected,
	});
}

<*
 Empties the lists of a `nodeGraph` a patch is about to replace, and keeps the
 others: the four share the node's strings and a reset frees them together,
 so a list that stays is copied aside — its strings into the frame's temp
 memory — and pushed back.

 @param node : `The index node_for answered with.`
*>
fn void UiLayer.reset_graph(&self, uint node, bool nodes, bool ports, bool wires, bool groups)
{
	UiNode* live = self.at(node);
	if (live == null) return;
	@pool()
	{
		cui::widgets::GraphNode[] kept_nodes;
		cui::widgets::GraphPort[] kept_ports;
		cui::widgets::GraphWire[] kept_wires;
		cui::widgets::GraphGroup[] kept_groups;
		if (!nodes)
		{
			kept_nodes = @tclone_slice(live.graph_nodes.array_view());
			foreach (&n : kept_nodes)
			{
				n.title = n.title.copy(tmem);
				n.tag = n.tag.copy(tmem);
			}
		}
		if (!ports)
		{
			kept_ports = @tclone_slice(live.graph_ports.array_view());
			foreach (&p : kept_ports) p.label = p.label.copy(tmem);
		}
		if (!wires) kept_wires = @tclone_slice(live.graph_wires.array_view());
		if (!groups)
		{
			kept_groups = @tclone_slice(live.graph_groups.array_view());
			foreach (&g : kept_groups) g.title = g.title.copy(tmem);
		}

		live.drop_list();
		foreach (n : kept_nodes)
		{
			n.title = n.title.len > 0 ? live.keep_listed(n.title) : "";
			n.tag = n.tag.len > 0 ? live.keep_listed(n.tag) : "";
			live.graph_nodes.push(n);
		}
		foreach (p : kept_ports)
		{
			p.label = p.label.len > 0 ? live.keep_listed(p.label) : "";
			live.graph_ports.push(p);
		}
		foreach (w : kept_wires) live.graph_wires.push(w);
		foreach (g : kept_groups)
		{
			g.title = g.title.len > 0 ? live.keep_listed(g.title) : "";
			live.graph_groups.push(g);
		}
	};
}

<*
 One entry of a `contextMenu`, in display order.

 @param node : `The index push_node answered with.`
*>
fn void UiLayer.push_context_item(&self, uint node, UiMenuEntry entry)
{
	UiNode* held = self.at(node);
	if (held == null) return;
	held.entries.push({
		.label = entry.label.len > 0 ? held.keep_listed(entry.label) : "",
		.category = entry.category.len > 0 ? held.keep_listed(entry.category) : "",
		.hint = entry.hint.len > 0 ? held.keep_listed(entry.hint) : "",
		.disabled = entry.disabled,
	});
}

// ============================================================================
// Patching one node
// ============================================================================

<*
 The fields `three.ui.patch(key, props)` may write.

 Deliberately narrower than `UiNodeSpec`: a patch changes a *value*, and
 anything that would change the shape of the tree is a `set`. The `has_` flags
 are what makes "leave this alone" different from "set this to zero", which is
 the whole point of the verb — a HUD patches `text` sixty times a second and
 must not silently reset the colour it was given once.
*>
struct UiPatch
{
	bool has_text;
	String text;
	bool has_value;
	float value;
	bool has_checked;
	bool checked;
	bool has_selected;
	usz selected;
	bool has_offset;
	float offset;
	bool has_disabled;
	bool disabled;
	bool has_color;
	Vec4 color;
	bool has_min;
	float min;
	bool has_max;
	float max;
	bool has_size;
	Vec2 size;
	// A `nodeGraph`'s view, and where a `contextMenu` opens.
	bool has_view;
	Vec2 pan;
	float zoom;
	bool has_at;
	Vec2 at;
}

<*
 The index a key names, for the list verbs below.

 @return? UI_NO_SUCH_KEY : `Nothing in the live tree carries that key.`
*>
fn uint? UiLayer.node_for(&self, String key)
{
	if (self.ui == null) return UI_NO_SUCH_KEY~;
	foreach (i, node : self.nodes)
	{
		if (node.key && node.key.str_view() == key) return (uint)i;
	}
	return UI_NO_SUCH_KEY~;
}

<*
 Writes the named fields of one live node and invalidates it.

 `request_layout` rather than `request_paint` wherever the value decides a size —
 a label's text and a checkbox's caption both do — and cui marks the ancestors on
 the way up, so asking the node is the correct direction.

 @param node : `The index node_for answered with.`
*>
fn void UiLayer.patch(&self, uint node, UiPatch fields)
{
	UiNode* live = self.at(node);
	if (live == null || live.element == null) return;
	cui::Element* elem = live.element;
	bool resize;

	switch (live.kind)
	{
		case LABEL:
			cui::widgets::Label* widget = elem.widget_as(cui::widgets::Label);
			// A readout written every frame with the value it already shows asks
			// for no picture: a panel draws only when something asked.
			bool same_text = !fields.has_text || widget.text == fields.text;
			bool same_color = !fields.has_color || widget.color == (cui::Color)fields.color;
			if (same_text && same_color) return;
			if (!same_text)
			{
				widget.text = live.retext(fields.text);
				resize = true;
			}
			if (fields.has_color) widget.color = (cui::Color)fields.color;
		case RECT:
			cui::widgets::Rectangle* widget = elem.widget_as(cui::widgets::Rectangle);
			if (fields.has_color) widget.style.color = (cui::Color)fields.color;
			if (fields.has_size)
			{
				widget.size = fields.size;
				resize = true;
			}
		case BUTTON:
			cui::widgets::Button* widget = elem.widget_as(cui::widgets::Button);
			if (fields.has_text)
			{
				widget.label = live.retext(fields.text);
				resize = true;
			}
			if (fields.has_color) widget.style.color = (cui::Color)fields.color;
			if (fields.has_size)
			{
				widget.size = fields.size;
				resize = true;
			}
		case CHECKBOX:
			cui::widgets::Checkbox* widget = elem.widget_as(cui::widgets::Checkbox);
			if (fields.has_checked) widget.checked = fields.checked;
			if (fields.has_text)
			{
				widget.label = live.retext(fields.text);
				resize = true;
			}
		case SLIDER:
			cui::widgets::Slider* widget = elem.widget_as(cui::widgets::Slider);
			if (fields.has_value) widget.value = fields.value;
			if (fields.has_min) widget.min = fields.min;
			if (fields.has_max) widget.max = fields.max;
			if (fields.has_disabled) widget.disabled = fields.disabled;
			if (fields.has_text)
			{
				widget.label = live.retext(fields.text);
				resize = true;
			}
		case DRAG_FLOAT:
			cui::widgets::DragFloat* widget = elem.widget_as(cui::widgets::DragFloat);
			if (fields.has_value && !widget.editing && !widget.drag.active()) widget.value = fields.value;
			if (fields.has_min) widget.min = fields.min;
			if (fields.has_max) widget.max = fields.max;
			if (fields.has_disabled) widget.disabled = fields.disabled;
			if (fields.has_text)
			{
				widget.label = live.retext(fields.text);
				resize = true;
			}
		case SELECT:
			cui::widgets::Select* widget = elem.widget_as(cui::widgets::Select);
			if (fields.has_selected) widget.selected = fields.selected;
			// A Select builds its own subtree, so a changed selection is a rebuild
			// of that subtree rather than a repaint of this element.
			elem.request_build();
		case TREE:
			cui::widgets::Tree* widget = elem.widget_as(cui::widgets::Tree);
			if (fields.has_selected) widget.selected = fields.selected;
		case TEXTFIELD:
			cui::widgets::TextField* widget = elem.widget_as(cui::widgets::TextField);
			if (fields.has_text) widget.set_text(elem, fields.text);
		case SCROLL:
			cui::widgets::Scroll* widget = elem.widget_as(cui::widgets::Scroll);
			if (fields.has_offset)
			{
				widget.scroll_offset = fields.offset;
				resize = true;
			}
		case DRAW:
			UiPainting* widget = elem.widget_as(UiPainting);
			if (fields.has_size)
			{
				widget.size = fields.size;
				resize = true;
			}
		case CONFIRM_DIALOG:
			// Putting the question up and taking it down is a patch and not a
			// rebuild, which is the only thing that makes a confirmation usable
			// from a class: a `set` would build a second `ConfirmDialog` element,
			// and the answer the user is halfway through giving would be to the
			// one that had just been thrown away.
			cui::widgets::ConfirmDialog* widget = elem.widget_as(cui::widgets::ConfirmDialog);
			if (fields.has_checked)
			{
				if (fields.checked)
				{
					@pool()
					{
						// Copied, and this is not defensive: `ask` clears its own
						// buffer before appending to it, so handing it a view OF
						// that buffer — which is what re-opening with nothing new
						// to say does — is an overlapping copy. cui guards
						// `FileBrowser.go_to` against exactly this case and does
						// not guard `ask`. The copy is gone at the end of the
						// call, by which time `ask` has finished reading it.
						String said = fields.has_text ? fields.text : widget.message.str_view().tcopy();

						// The callbacks the node was built with, again: `ask`
						// reads them at the moment the answer is given, so
						// re-asking with the pair already on the widget keeps
						// whichever of the two the snapshot attached and drops
						// neither.
						widget.ask(elem, said, widget.on_confirm, widget.on_decline);
					};
				}
				else
				{
					widget.withdraw(elem);
				}
			}
			else if (fields.has_text && widget.asking(elem))
			{
				widget.ask(elem, fields.text, widget.on_confirm, widget.on_decline);
			}
			// Returns rather than falling through to the invalidation below, and
			// that is load-bearing. A `ConfirmDialog` is a composite with no paint
			// of its own, so `request_paint` routes to `request_build` — and its
			// `build` reads `open_when_built` and clears it on the way past. So
			// asking politely for a repaint here would rebuild the panel `ask`
			// has just opened, closed. Both verbs invalidate correctly already.
			return;
		case DIALOG:
			// Up and down is a patch and not a rebuild, and on this kind that is
			// not a convenience: a `set` builds a new element and a NEW BODY, so
			// everything the panel was holding — the text in a field, where a
			// list was scrolled — would go with it. The borrowed body is what
			// makes closing cheap, and this is the verb that reaches it.
			cui::widgets::Dialog* widget = elem.widget_as(cui::widgets::Dialog);
			if (fields.has_checked)
			{
				self.closing_dialog = true;
				defer self.closing_dialog = false;
				widget.set_open(elem, fields.checked);
			}
			if (fields.has_text)
			{
				// The bar reads the title at BUILD time and holds a copy of the
				// view, so a new one is a rebuild of the panel rather than a
				// repaint of it — which costs the focus of anything in the body,
				// since `Ui.release` hands the keyboard up on the way past. That
				// is the price of renaming a panel while it is open, and it is
				// cheaper than the alternative, which is doing nothing and saying
				// nothing about it.
				widget.title = live.retext(fields.text);
				elem.request_build();
			}
			// `set_open` asks for its own build, and a dialog that was handed
			// neither field wants no invalidation at all — the fall-through below
			// would repaint the backdrop and leave the panel exactly as it was.
			return;
		case NODE_GRAPH:
			// A pan or zoom from the script: one matrix write, the cheap path.
			if (fields.has_view)
			{
				cui::widgets::NodeGraph* graph = elem.widget_as(cui::widgets::NodeGraph);
				graph.set_view(elem, { .pan = fields.pan, .zoom = fields.zoom, .zoom_min = graph.view.zoom_min, .zoom_max = graph.view.zoom_max });
			}
			return;
		case CONTEXT_MENU:
			// Open and closed are a patch, like a dialog's: a menu opened by a
			// right-click is a value change, and a rebuild would lose what has
			// been typed into its search.
			cui::widgets::ContextMenu* menu = elem.widget_as(cui::widgets::ContextMenu);
			if (fields.has_checked)
			{
				if (fields.checked)
				{
					menu.open_at(elem, fields.has_at ? fields.at : menu.at);
				}
				else
				{
					menu.close(elem);
				}
			}
			return;
		default:
			break;
	}

	if (resize)
	{
		elem.request_layout();
	}
	else
	{
		elem.request_paint();
	}
}

<*
 Replaces the one string a node's widget borrows, in place.

 One buffer per node rather than a copy per call, because this is the verb a
 readout uses sixty times a second. Safe to overwrite: the caller assigns the new
 view to the widget in the same breath, and cui's cached paint output holds glyph
 quads rather than the string they were measured from — so nothing is still
 reading the old bytes by the time the next layout runs.
*>
fn String UiNode.retext(&self, String text)
{
	if (!self.patched) self.patched.init(mem, text.len);
	self.patched.clear();
	self.patched.append(text);
	return self.patched.str_view();
}

<*
 Empties a live node's list — its ops, its options or its rows — so a patch can
 fill it again. `relist` is what puts the widget back in touch with it.
*>
fn void UiLayer.reset_list(&self, uint node)
{
	UiNode* live = self.at(node);
	if (live == null) return;
	live.drop_list();
}

<*
 Points a live node's widget at the array it has just been given, and asks for a
 frame.
*>
fn void UiLayer.relist(&self, uint node)
{
	UiNode* live = self.at(node);
	if (live == null || live.element == null) return;
	repoint_node(live);

	// A `fileBrowser` whose mask was replaced has to read the directory again:
	// the filter is applied when the listing is taken and nowhere else, so
	// re-pointing alone would change what the browser is allowed to show and not
	// what it is showing. Guarded on the widget having mounted, because the
	// buffer `rescan` reads the directory out of is made there.
	if (live.kind == UiNodeKind.FILE_BROWSER)
	{
		cui::widgets::FileBrowser* browser = live.element.widget_as(cui::widgets::FileBrowser);
		if (browser.directory.data() != null) browser.rescan();
	}

	// A graph re-measures its cards: a list that changed length is new data
	// their cached answers were not for.
	if (live.kind == UiNodeKind.NODE_GRAPH)
	{
		live.element.widget_as(cui::widgets::NodeGraph).refresh(live.element);
	}

	live.element.request_layout();
	self.ui.request_frame();
}

// ============================================================================
// Measuring
// ============================================================================

<*
 What a string will take, in pixels.

 Drawing text by hand is useless without it — centring a readout inside an arc is
 arithmetic on a measured width — and this is the same measurement `Painter.text`
 returns, so a script positioning by it lands where cui puts the glyphs.

 Brings the layer up, because the answer needs the font.

 @param size : `Em size in px. Zero uses cui's default.`
 @return `Width and height of the line box.`
*>
fn Vec2? UiLayer.measure(&self, Gpu* gpu, Target* target, String text, uint font, float size)
{
	self.ensure(gpu, target)!;
	return self.ui.text.measure(font, text, size);
}

// ============================================================================
// Events, on their way out
// ============================================================================

<*
 Sends one event to whoever is listening, naming the node by its element.

 Used by the widgets this file writes, which know their own element.
*>
fn void ui_fire(cui::Element* elem, UiEvent event) @local
{
	if (elem == null) return;
	UiLayer* layer = elem.ui.inherit(UiLayer) ?? null;
	if (layer == null || layer.listener == null) return;
	foreach (i, node : layer.nodes)
	{
		if (node.element == elem)
		{
			layer.listener(layer.host, (uint)i, event);
			return;
		}
	}
}

<*
 Sends one event to whoever is listening, working out which node fired it.

 cui's widget callbacks take the `Ui` and nothing else — deliberately, because
 cui has no app type to name — so the firing node has to be recovered from the
 interactivity state, which is exactly what `process_input` has just finished
 setting. The three candidates are the three ways a widget can be talking:

 - `captured` for anything mid-gesture. A slider dragged past its own edge is
   still the captured element, which is the half that matters for a drag.
 - `hovered` for a press, which is dispatched before the capture is recorded.
 - `focused` for a key, which is the only thing a text field ever answers to.

 A text field asks `focused` first. Typing is a key, and the pointer resting on
 some other field while it happens is the ordinary case: asked in the order a
 button wants, every keystroke would land in whichever field the mouse was over.

 The kind is what disambiguates a nesting — a button inside a tree row finds the
 button, because the walk stops at the first ancestor of the kind that asked.
*>
fn void ui_signal(cui::Ui* ui, UiNodeKind kind, UiEvent event) @local
{
	UiLayer* layer = ui.inherit(UiLayer) ?? null;
	if (layer == null || layer.listener == null) return;

	int at = kind == UiNodeKind.TEXTFIELD ? layer.locate(ui.focused, kind) : -1;
	if (at < 0) at = layer.locate(ui.captured, kind);
	if (at < 0) at = layer.locate(ui.hovered, kind);
	if (at < 0) at = layer.locate(ui.focused, kind);
	if (at < 0) return;

	layer.listener(layer.host, (uint)at, event);
}

<*
 The nearest node of this kind at or above `from`, or -1.
*>
fn int UiLayer.locate(&self, cui::Element* from, UiNodeKind kind)
{
	for (cui::Element* e = from; e != null; e = e.parent)
	{
		foreach (i, node : self.nodes)
		{
			if (node.element == e && node.kind == kind) return (int)i;
		}
	}
	return -1;
}

fn void ui_click(cui::Ui* ui) @local
{
	ui_signal(ui, UiNodeKind.BUTTON, { .kind = UiEventKind.CLICK });
}

fn void ui_toggle(cui::Ui* ui, bool checked) @local
{
	ui_signal(ui, UiNodeKind.CHECKBOX, { .kind = UiEventKind.TOGGLE, .flag = checked });
}

fn void ui_slide(cui::Ui* ui, float value) @local
{
	ui_signal(ui, UiNodeKind.SLIDER, { .kind = UiEventKind.SLIDE, .value = value });
}

<*
 How much bigger than a widget's default text a snapshot's `textSize` is: what
 its padding and boxes are scaled by, so the whole widget follows the text.
*>
fn float ui_text_scale(float text_size, float default_size) @local
{
	return text_size > 0 ? text_size / default_size : 1.0f;
}

<*
 A Select's style for a `textSize`: the default, with its rows and padding
 scaled to the text. Zero is the default whole.
*>
fn cui::widgets::MenuStyle ui_select_style(float text_size, cui::widgets::Theme* theme = null) @local
{
	cui::widgets::MenuStyle base = theme != null ? theme.menu_style() : cui::widgets::DEFAULT_MENU_STYLE;
	if (text_size <= 0) return base;
	float k = text_size / base.text_size;
	return { ...base, .text_size = text_size, .bar_height = base.bar_height * k, .item_height = base.item_height * k, .pad_x = base.pad_x * k };
}

fn void ui_drag_float_change(cui::Element* elem, float value) @local
{
	ui_fire(elem, { .kind = UiEventKind.SLIDE, .value = value });
}

fn void ui_drag_float_commit(cui::Element* elem, float value) @local
{
	ui_fire(elem, { .kind = UiEventKind.COMMIT, .value = value });
}

fn void ui_commit(cui::Ui* ui, float value) @local
{
	ui_signal(ui, UiNodeKind.SLIDER, { .kind = UiEventKind.COMMIT, .value = value });
}

fn void ui_pick(cui::Ui* ui, usz index) @local
{
	ui_signal(ui, UiNodeKind.SELECT, { .kind = UiEventKind.PICK, .index = index });
}

fn void ui_row_select(cui::Ui* ui, usz row) @local
{
	ui_signal(ui, UiNodeKind.TREE, { .kind = UiEventKind.ROW_SELECT, .index = row });
}

fn void ui_row_toggle(cui::Ui* ui, usz row) @local
{
	ui_signal(ui, UiNodeKind.TREE, { .kind = UiEventKind.ROW_TOGGLE, .index = row });
}

// A row picked with the modifier keys, as bits in `modifiers` order: shift 1,
// ctrl 2, alt 4. Rides on `item`, since ROW_SELECT already has `index`.
fn void ui_row_pick(cui::Ui* ui, usz row, cui::Modifiers mods) @local
{
	usz bits = (usz)((mods.shift ? 1 : 0) | (mods.ctrl ? 2 : 0) | (mods.alt ? 4 : 0));
	ui_signal(ui, UiNodeKind.TREE, { .kind = UiEventKind.ROW_SELECT, .index = row, .item = bits });
}

fn void ui_row_switch(cui::Ui* ui, usz row, usz column) @local
{
	ui_signal(ui, UiNodeKind.TREE, { .kind = UiEventKind.ROW_SWITCH, .index = row, .item = column });
}

fn void ui_row_context(cui::Ui* ui, usz row, Vec2 at) @local
{
	ui_signal(ui, UiNodeKind.TREE, { .kind = UiEventKind.ROW_CONTEXT, .index = row, .at = at });
}

fn void ui_typed(cui::Ui* ui, String text) @local
{
	ui_signal(ui, UiNodeKind.TEXTFIELD, { .kind = UiEventKind.TEXT_CHANGE, .text = text });
}

fn void ui_submit(cui::Ui* ui, String text) @local
{
	ui_signal(ui, UiNodeKind.TEXTFIELD, { .kind = UiEventKind.TEXT_SUBMIT, .text = text });
}

// ----------------------------------------------------------------------------
// A node graph and a context menu, on their way out

<*
 A `nodeGraph`'s look for a `textSize`: the default, with the card's rows and
 header scaled to the text. Zero is the default whole.
*>
fn cui::widgets::NodeGraphStyle ui_graph_style(UiNodeSpec spec, cui::widgets::Theme* theme = null) @local
{
	cui::widgets::NodeGraphStyle s = cui::widgets::DEFAULT_NODE_GRAPH_STYLE;
	if (theme != null)
	{
		s.plane.background = theme.surface;
		s.card = theme.panel;
		s.header = theme.control;
		s.card_border = theme.border;
		s.title = theme.text;
		s.label = theme.text;
		s.dim = theme.muted;
		s.selected = theme.accent;
		s.running = theme.success;
		s.error = theme.danger;
		s.radius = theme.base_radius();
		s.box_border = theme.accent;
		s.box_fill = (cui::Color)(Vec4){ theme.accent.x, theme.accent.y, theme.accent.z, 0.12 };
	}
	if (spec.text_size > 0)
	{
		float k = spec.text_size / s.text_size;
		s.text_size = spec.text_size;
		s.header_height *= k;
		s.row_height *= k;
		s.pad *= k;
		s.port_radius *= k;
	}
	if (spec.radii.x > 0) s.radius = spec.radii.x;
	s.plane.dots = spec.graph_dots;
	s.plane.background = ui_color(spec.graph_plane, s.plane.background);
	if (spec.graph_grid.w > 0)
	{
		s.plane.grid = (cui::Color)spec.graph_grid;
		// The major lines a step brighter than the minor ones, as cui's own are.
		s.plane.grid_major = (cui::Color)(Vec4){ spec.graph_grid.x, spec.graph_grid.y, spec.graph_grid.z, math::min(spec.graph_grid.w * 2, 1.0f) };
	}
	s.card = ui_color(spec.graph_card, s.card);
	s.header = ui_color(spec.graph_header, s.header);
	s.card_border = ui_color(spec.graph_border, s.card_border);
	s.title = ui_color(spec.text_color, s.title);
	s.label = ui_color(spec.text_color, s.label);
	s.selected = ui_color(spec.accent, s.selected);
	s.box_border = ui_color(spec.accent, s.box_border);
	if (spec.accent.w > 0) s.box_fill = (cui::Color)(Vec4){ spec.accent.x, spec.accent.y, spec.accent.z, 0.12 };
	return s;
}

fn void ui_graph(cui::Ui* ui, UiEvent event) @local
{
	event.kind = UiEventKind.GRAPH;
	ui_signal(ui, UiNodeKind.NODE_GRAPH, event);
}

fn void ui_graph_select(cui::Ui* ui, sz node, cui::SelectMode mode) @local
{
	ui_graph(ui, { .graph = SELECT, .target = node, .item = (usz)mode.ordinal });
}

fn void ui_graph_box(cui::Ui* ui, usz[] nodes, cui::SelectMode mode) @local
{
	ui_graph(ui, { .graph = BOX, .list = nodes, .item = (usz)mode.ordinal });
}

fn void ui_graph_move(cui::Ui* ui, Vec2 delta, bool done) @local
{
	ui_graph(ui, { .graph = MOVE, .at = delta, .flag = done });
}

fn void ui_graph_connect(cui::Ui* ui, usz from, usz to) @local
{
	ui_graph(ui, { .graph = CONNECT, .index = from, .item = to });
}

fn void ui_graph_disconnect(cui::Ui* ui, usz wire) @local
{
	ui_graph(ui, { .graph = DISCONNECT, .index = wire });
}

fn void ui_graph_wire_select(cui::Ui* ui, usz wire, cui::SelectMode mode) @local
{
	ui_graph(ui, { .graph = WIRE_SELECT, .index = wire, .item = (usz)mode.ordinal });
}

fn void ui_graph_wire_dropped(cui::Ui* ui, usz port, Vec2 plane, Vec2 screen) @local
{
	ui_graph(ui, { .graph = WIRE_DROPPED, .index = port, .at = plane, .screen = screen });
}

fn void ui_graph_context(cui::Ui* ui, cui::widgets::GraphTarget target, sz index, Vec2 plane, Vec2 screen) @local
{
	ui_graph(ui, { .graph = CONTEXT, .index = (usz)target.ordinal, .target = index, .at = plane, .screen = screen });
}

fn void ui_graph_command(cui::Ui* ui, cui::widgets::GraphCommand command) @local
{
	ui_graph(ui, { .graph = COMMAND, .index = (usz)command.ordinal });
}

fn void ui_graph_add(cui::Ui* ui, Vec2 plane, Vec2 screen) @local
{
	ui_graph(ui, { .graph = ADD, .at = plane, .screen = screen });
}

fn void ui_graph_view(cui::Ui* ui, cui::View2D view) @local
{
	ui_graph(ui, { .graph = VIEW, .at = view.pan, .value = view.scale() });
}

fn void ui_graph_collapse(cui::Ui* ui, usz node) @local
{
	ui_graph(ui, { .graph = COLLAPSE, .target = (sz)node });
}

fn void ui_graph_group_move(cui::Ui* ui, usz group, Vec2 delta, bool resize, bool done) @local
{
	ui_graph(ui, { .graph = GROUP_MOVE, .index = group, .at = delta, .item = resize ? 1 : 0, .flag = done });
}

fn void ui_graph_group_select(cui::Ui* ui, usz group, cui::SelectMode mode) @local
{
	ui_graph(ui, { .graph = GROUP_SELECT, .index = group, .item = (usz)mode.ordinal });
}

<*
 Whether a wire may run from `from` to `to`, asked of the script while one is
 dragged. Yes when nobody is answering, which is the graph's own default too.
*>
fn bool ui_graph_can_connect(cui::Ui* ui, usz from, usz to) @local
{
	UiLayer* layer = ui.inherit(UiLayer) ?? null;
	if (layer == null || layer.query == null) return true;
	int at = layer.locate(ui.captured, UiNodeKind.NODE_GRAPH);
	if (at < 0) at = layer.locate(ui.hovered, UiNodeKind.NODE_GRAPH);
	if (at < 0) return true;
	return layer.query(layer.host, (uint)at, { .kind = UiEventKind.GRAPH, .graph = CONNECT, .index = from, .item = to });
}

fn void ui_menu_choose(cui::Ui* ui, usz index) @local
{
	ui_signal(ui, UiNodeKind.CONTEXT_MENU, { .kind = UiEventKind.MENU_CHOOSE, .index = index });
}

fn void ui_menu_dismiss(cui::Ui* ui) @local
{
	ui_signal(ui, UiNodeKind.CONTEXT_MENU, { .kind = UiEventKind.DISMISS });
}

fn void ui_confirm(cui::Ui* ui) @local
{
	ui_signal(ui, UiNodeKind.CONFIRM_DIALOG, { .kind = UiEventKind.CONFIRM });
}

<*
 Every way out of a confirmation that is not the confirming button — Cancel, the
 close glyph, ESC.

 It reaches the node the same way a click does even though the panel is on its
 way out, because cui defers the release to the build pass: the subtree the
 answer came from is still hanging off this node's element while the callback
 runs, which is exactly what `locate` walks.
*>
fn void ui_decline(cui::Ui* ui) @local
{
	ui_signal(ui, UiNodeKind.CONFIRM_DIALOG, { .kind = UiEventKind.DISMISS });
}

<*
 A `dialog` the user put away: the close glyph, ESC, or a press on a
 close-outside backdrop.

 `Dialog.set_open` runs `on_close` for every one of those AND for the script's
 own `patch({ open: false })` — cui says as much: "whoever asked for the close".
 That is the right contract for a widget, where "it went away" is the useful
 fact, and the wrong one for a binding: a script that has just closed a panel
 does not need to hear that the panel is closed, and a handler that answered by
 writing its own state again would be a re-render provoked by itself. So the one
 case that is not news is dropped, which is exactly what cui does one widget over
 with its question's `withdrawing` flag.

 It reaches the node the same way a confirmation's dismissal does — cui defers
 the release to the build pass, so the panel the click came from is still hanging
 off this node's element while the callback runs, which is what `locate` walks.
 ESC arrives through `focused` instead, which `set_open` put on the dialog when
 it opened.
*>
fn void ui_dialog_close(cui::Ui* ui) @local
{
	UiLayer* layer = ui.inherit(UiLayer) ?? null;
	if (layer != null && layer.closing_dialog) return;
	ui_signal(ui, UiNodeKind.DIALOG, { .kind = UiEventKind.DIALOG_DISMISS });
}

<*
 Which title and which entry, worked out from the row the release landed on.

 cui puts `on_select` on the `MenuItem` and hands it nothing but the `Ui`, so an
 entry cannot say which of the hundred on a bar it is — and unlike every other
 widget here there is no per-node function to give it, because the function is
 per item. Both coordinates are recovered from the tree instead:

 - **the entry** is its position among its siblings. A dropdown's `Column` holds
   one element per entry, separators included and in push order, so the child
   index IS the index into the items the snapshot pushed.
 - **the title** is the bar's own `open`, which is still the menu being chosen
   from: `MenuItemRow` closes the bar after the callback returns, not before.

 Matching on the label instead was the obvious alternative and is worse: two
 menus may carry the same word, and `Edit > Copy` and `View > Copy` would then be
 one event.
*>
fn void ui_menu_pick(cui::Ui* ui) @local
{
	UiLayer* layer = ui.inherit(UiLayer) ?? null;
	if (layer == null || layer.listener == null) return;

	// Captured first for the same reason `ui_signal` reads it first: the press
	// that armed this release is what took the capture, and the pointer may have
	// left the row by the time the button came up.
	cui::Element* row = ui_menu_row(ui.captured);
	if (row == null) row = ui_menu_row(ui.hovered);
	if (row == null || row.parent == null) return;

	usz entry;
	bool found;
	foreach (i, sibling : row.parent.children)
	{
		if (sibling != row) continue;
		entry = (usz)i;
		found = true;
		break;
	}
	if (!found) return;

	cui::Element* bar = row.widget_as(cui::widgets::MenuItemRow).bar;
	if (bar == null) return;
	int at = layer.locate(bar, UiNodeKind.MENU);
	if (at < 0) return;

	usz open = bar.widget_as(cui::widgets::MenuBar).open;
	if (open == 0) return;

	layer.listener(layer.host, (uint)at, { .kind = UiEventKind.MENU_PICK, .index = open - 1, .item = entry });
}

// The nearest dropdown entry at or above `from`, or null. A walk rather than a
// cast because a menu row is a leaf today and need not stay one.
fn cui::Element* ui_menu_row(cui::Element* from) @local
{
	for (cui::Element* e = from; e != null; e = e.parent)
	{
		if (e.is_widget(cui::widgets::MenuItemRow)) return e;
	}
	return null;
}

<*
 Whether a path is at or under a root.

 An empty root is "no confinement" rather than "nothing is inside it", which is
 the reading a browser that is not rooted needs — see `UiNodeSpec.root`. The
 separator test is what stops `/home/ada/models-old` counting as inside
 `/home/ada/models`.
*>
fn bool ui_inside(String path, String root) @local
{
	if (root.len == 0) return true;
	if (path.len < root.len || !path.starts_with(root)) return false;
	return path.len == root.len || path[root.len] == '/';
}

<*
 A path as the script would have written it: relative to the browser's root, with
 the scheme it opened under.

 So that a path out of `onChoose` is a path `three.load` accepts, which is the
 same promise `three.inventory` makes about the paths it hands back. The root
 itself comes out empty — there is no name for "here" that is also a filename.

 The answer either points into `path` or into the temp allocator, so it is good
 for the call and no longer, which is what `UiEvent.text` already says of itself.
*>
fn String UiNode.written(&self, String path)
{
	if (self.root.len == 0) return path;
	if (!ui_inside(path, self.root)) return "";
	String tail = path.len > self.root.len ? path[self.root.len + 1..] : "";
	return self.scheme.len == 0 ? tail : string::tformat("%s%s", self.scheme, tail);
}

fn void ui_file_choose(cui::Ui* ui, String path) @local
{
	ui_file_report(ui, UiEventKind.FILE_CHOOSE, path);
}

fn void ui_file_select(cui::Ui* ui, String path) @local
{
	ui_file_report(ui, UiEventKind.FILE_SELECT, path);
}

// A row's path, on its way out. Located like every other pointer-driven event,
// and rewritten by the node whose confinement it landed in.
fn void ui_file_report(cui::Ui* ui, UiEventKind kind, String path) @local
{
	UiLayer* layer = ui.inherit(UiLayer) ?? null;
	if (layer == null || layer.listener == null) return;

	int at = layer.locate(ui.captured, UiNodeKind.FILE_BROWSER);
	if (at < 0) at = layer.locate(ui.hovered, UiNodeKind.FILE_BROWSER);
	if (at < 0) at = layer.locate(ui.focused, UiNodeKind.FILE_BROWSER);
	if (at < 0) return;

	@pool()
	{
		layer.listener(layer.host, (uint)at, { .kind = kind, .text = layer.nodes[at].written(path) });
	};
}

<*
 The listing moved, and the one place the root is enforced.

 cui's `FileBrowser` walks wherever the rows take it — `..` at any depth, up to
 the filesystem root — and giving it a root of its own would be a change to cui,
 which is a library this repository shares. So the confinement is applied from
 outside, on the report every move already makes: a move that landed outside is
 sent straight back to the root and told nobody. The bounce recurses exactly
 once, because the root is inside itself.

 The engine's own browsers are not rooted — a script reads the whole disk — so
 this acts only for a node whose spec carries a root.

 Located by the identity of the string rather than by the pointer, because this
 one also fires from `mount`, where there is nothing hovered, captured or focused
 to work back from. Both of cui's call sites pass `directory.str_view()`, so the
 pointer names the widget exactly.
*>
fn void ui_file_directory(cui::Ui* ui, String path) @local
{
	UiLayer* layer = ui.inherit(UiLayer) ?? null;
	if (layer == null) return;

	int at = -1;
	foreach (i, node : layer.nodes)
	{
		if (node.kind != UiNodeKind.FILE_BROWSER || node.element == null) continue;
		if (node.element.widget_as(cui::widgets::FileBrowser).directory.str_view().ptr != path.ptr) continue;
		at = (int)i;
		break;
	}
	if (at < 0) return;

	UiNode* node = &layer.nodes[at];
	if (!ui_inside(path, node.root))
	{
		// The bounce goes through `go_to`, which fires this handler again from
		// wherever it lands — so a root that does not contain ITSELF recurses
		// until the stack is gone. A root typed with a trailing separator was
		// exactly that root, and the crash was a stack overflow inside a string
		// format rather than anything to do with browsing. The root is trimmed
		// where it is set now; this is the guard that keeps the class of bug to
		// a browser that will not move rather than a process that dies.
		if (layer.confining) return;
		layer.confining = true;
		defer layer.confining = false;
		node.element.widget_as(cui::widgets::FileBrowser).go_to(node.element, node.root);
		return;
	}

	if (layer.listener == null) return;
	@pool()
	{
		layer.listener(
			layer.host,
			(uint)at,
			{ .kind = UiEventKind.FILE_DIRECTORY, .text = node.written(path) }
		);
	};
}

// ============================================================================
// The frame
// ============================================================================

<*
 Syncs the display backing scale and sends copy and paste through this window's clipboard.
*>
fn void UiLayer.use_window(&self, c3w::Window* window)
{
	if (window == null) return;
	self.set_window_scale(window.scale());
	if (self.clipboard.user == window) return;
	self.clipboard = { .read = &window_clipboard_read, .write = &window_clipboard_write, .user = window };
}

fn String window_clipboard_read(void* window, std::core::mem::alloc::Allocator alloc) @local => ((c3w::Window*)window).clipboard(alloc);
fn void window_clipboard_write(void* window, String text) @local => ((c3w::Window*)window).set_clipboard(text);

<*
 One frame of input, and the two questions the rest of the loop asks afterwards.

 `Cursor` is already in the interface's coordinates — image pixels, top-left
 origin — because `WindowView.cursor` put it there for the raycast. The buttons
 are in `cui::MouseButton` order (LEFT, RIGHT, MIDDLE), which is the order
 `Cursor` already carries them in, and `cui::Key` values are the X11 codes
 `c3w::EventKey.code` already holds.

 Sets `wants_pointer` and `wants_keys`. `captured` is the half that matters for
 a drag — the pointer can leave the widget mid-gesture and the widget still owns
 it — and `focused` is the one that keeps typing in a text field out of WASD.

 Widget callbacks run from inside here, which is why `dispatching` is raised
 around the call: a handler that rebuilds the tree would be restructuring the
 one cui is dispatching on. The listener is expected to queue and to apply
 afterwards; `js/bind_ui.c3` is where that happens.

 @param cursor : `This frame's pointer, from WindowView.cursor.`
 @param keys : `What the window said about the keyboard.`
 @param text : `What was typed this frame. Borrowed for the call only.`
 @param dt_ms : `Milliseconds since the last frame.`
*>
fn void UiLayer.feed(&self, Cursor cursor, KeyBits keys, String text, float dt_ms)
{
	if (self.ui == null || self.hidden)
	{
		self.wants_pointer = false;
		self.wants_keys = false;
		self.taken = { };
		return;
	}

	self.held.clear();
	foreach (key : c3w::EventKey::values)
	{
		if (key.code != 0 && keys.has(key)) self.held.push((cui::Key)key.code);
	}

	cui::InputFrame frame = {
		// Into the interface's own coordinates, which are the target's pixels
		// until something sets `scale`.
		.mouse = self.points({ cursor.x, cursor.y }),
		.buttons = { cursor.down, cursor.right, cursor.middle },
		.scroll = cursor.scroll,
		.scroll_x = cursor.scroll_x,
		.text = text,
		.keys_down = self.held.array_view(),
	};

	self.dispatching = true;
	defer self.dispatching = false;
	self.ui.process_input(frame, dt_ms / 1000.0f);

	self.wants_pointer = self.ui.hovered != null || self.ui.captured != null;
	// The whole keyboard only while a text field has it: typing is every key,
	// and WASD under a name being typed is the case this exists for. Anything
	// else that is focused — a node editor, a menu — takes the keys it uses and
	// no others, so a shortcut it does nothing with still reaches the script.
	cui::Element* focused = self.ui.focused;
	self.wants_keys = focused != null && focused.is_widget(cui::widgets::TextField);
	self.taken = { };
	foreach (key : c3w::EventKey::values)
	{
		if (key.code != 0 && keys.has(key) && self.ui.key_taken((cui::Key)key.code)) self.taken.set(key);
	}
}

<*
 Synthetic input from an agent or a test (`cui::Ui.click` and the rest), with
 `dispatching` raised as `feed` raises it. Nothing happens without a Ui.
*>
macro void UiLayer.@drive(&self; @body(cui::Ui* ui))
{
	if (self.ui == null) return;
	self.dispatching = true;
	defer self.dispatching = false;
	@body(self.ui);
}

<*
 Screenshot pixels per interface point, for a frame at most `max_edge` long.
*>
fn float UiLayer.image_scale(&self, uint width, uint height, uint max_edge)
{
	float k = self.scale > 0 ? self.scale : 1;
	uint edge = math::max(width, height);
	if (edge > max_edge) k *= (float)max_edge / edge;
	return k;
}

<*
 The pointer shape the interface is asking for, or ARROW when it has no opinion.

 Resolved by `process_input` from the hovered chain, so a handle that closes its
 hand on the press beginning a drag is right on the same frame. Read only while
 `wants_pointer` — off the interface, `cursor_shape` in `main.c3` still answers.
*>
fn c3w::CursorShape UiLayer.cursor_shape(&self)
{
	if (self.ui == null) return c3w::CursorShape.ARROW;
	switch (self.ui.cursor)
	{
		case cui::Cursor.POINTING_HAND: return c3w::CursorShape.POINTING_HAND;
		case cui::Cursor.IBEAM: return c3w::CursorShape.IBEAM;
		case cui::Cursor.CROSSHAIR: return c3w::CursorShape.CROSSHAIR;
		case cui::Cursor.OPEN_HAND: return c3w::CursorShape.OPEN_HAND;
		case cui::Cursor.CLOSED_HAND: return c3w::CursorShape.CLOSED_HAND;
		case cui::Cursor.RESIZE_H: return c3w::CursorShape.RESIZE_H;
		case cui::Cursor.RESIZE_V: return c3w::CursorShape.RESIZE_V;
		default: return c3w::CursorShape.ARROW;
	}
}

<*
 Puts RGBA pixels on the GPU for an IMAGE op, or replaces the ones behind a
 handle this layer gave out before.

 Replacing at the same size is a copy into the image already there, which is
 what makes a preview that changes every step affordable. See
 `CanvasPass.update_pixels` for what a new size costs.

 @param handle : `0 for a new texture; otherwise one this returned and nobody has released.`
 @param linear : `Bilinear sampling, for a picture shown at a size other than its own.`
 @return `The handle to draw with — handle itself when one was given. UI_NO_SUCH_KEY when handle is not a live texture of this layer, UI_NO_TREE before ensure, or the device's own fault.`
*>
fn uint? UiLayer.texture(&self, char[] rgba, uint width, uint height, uint handle = 0, bool linear = true)
{
	if (self.ui == null) return UI_NO_TREE~;
	// Every picture is a frame to draw, including one whose element did not
	// change: the drawings name the handle, and the handle's pixels are new.
	self.ui.frame_requested = true;
	if (handle != 0)
	{
		if (!self.owns_texture(handle)) return UI_NO_SUCH_KEY~;
		self.pass.update_pixels((cui::Texture)handle, rgba, width, height, linear)!;
		return handle;
	}
	if (self.spare.len() > 0)
	{
		uint reused = self.spare.pop()!!;
		defer catch self.spare.push(reused);
		self.pass.update_pixels((cui::Texture)reused, rgba, width, height, linear)!;
		self.textures.push(reused);
		return reused;
	}
	uint made = (uint)self.pass.load_pixels(rgba, width, height, linear)!;
	self.textures.push(made);
	return made;
}

fn bool UiLayer.owns_texture(&self, uint handle)
{
	foreach (t : self.textures) if (t == handle) return true;
	return false;
}

<*
 Gives a texture back for the next `texture` call to reuse. Drawing with it
 afterwards draws whatever it is reused for, so a script lets go of it first.
*>
fn void UiLayer.release_texture(&self, uint handle)
{
	foreach (i, t : self.textures)
	{
		if (t != handle) continue;
		self.textures.remove_at(i);
		self.spare.push(handle);
		return;
	}
}

<*
 Every texture the closing context made, back to the spare list — a reload or a
 new runtime reuses them instead of growing the array again.
*>
fn void UiLayer.release_textures(&self)
{
	foreach (t : self.textures) self.spare.push(t);
	self.textures.clear();
}

<*
 Whether the loop may sleep as far as the interface is concerned.

 cui sets `frame_requested` on every invalidation — paint, layout, transform,
 mount, unmount — and a running animation re-arms it every frame the way a
 Flutter `Ticker` does. Reading clears it, because the answer is about the frame
 that just went out.
*>
fn bool UiLayer.idle(&self)
{
	if (self.ui == null) return true;
	bool wanted = self.ui.frame_requested;
	self.ui.frame_requested = false;
	if (wanted) self.frame_serial++;
	return !wanted;
}

<*
 The same answer as `idle`, kept rather than consumed.

 `idle` is read-clearing and the host reads it before the frame is drawn, so by
 the time `Renderer.picture_key` runs the flag is already gone. This is the
 running count of how many times it has been set, which a key can compare against
 the last one it saw. It clears nothing, and it counts a request nobody has
 consumed so that a host which never calls `idle` still sees the interface move.
*>
fn uint UiLayer.picture_serial(&self)
{
	if (self.ui != null && self.ui.frame_requested) self.frame_serial++;
	return self.frame_serial;
}

<*
 Everything that has to happen outside a render pass: the flush, the glyph
 atlas, and the buffers the shader reads by address.

 `upload` bakes glyphs, may grow a buffer — which idles the GPU — and may
 rebuild the pipeline when the texture count changed, so it cannot be inside a
 rendering. It also calls `ui.flush()` between the two glyph-atlas syncs it has
 to sit between; that ordering is the classic embedding bug and cui deliberately
 does not leave it to the host.

 Its concurrency contract is *one upload per submitted frame, having waited for
 the frame `CANVAS_SLOTS` submissions back*. `CANVAS_SLOTS` is 2, which is
 `MAX_FRAMES_IN_FLIGHT`, and every path into `record_scene` opens with that
 fence wait — `frame()`, `capture()` and `render_offscreen()` alike. A fourth
 path has to keep it.
*>
fn void? UiLayer.upload(&self, Target* target)
{
	return self.upload_sized(target.extent);
}

<*
 `upload` for a layer drawn into an image of its own, under the same contract.

 @param extent : `The pixels of the image record will draw into.`
*>
fn void? UiLayer.upload_sized(&self, vk::Extent2D extent)
{
	if (self.ui == null) return;
	self.pass.upload(self.ui, self.points({ (float)extent.width, (float)extent.height }))!;
}

<*
 Whether anything asked for a picture since the last `take_request`: a paint,
 a layout, a mount, an animation's tick. Read and cleared by a layer drawn into
 an image of its own, which draws only when this says so.
*>
fn bool UiLayer.take_request(&self)
{
	if (self.ui == null || !self.ui.frame_requested) return false;
	self.ui.frame_requested = false;
	return true;
}

<*
 The draw, inside a rendering `Target.begin_overlay` or `Composite.begin_overlay`
 opened.

 One instanced draw call, whatever the interface contains. A frame with nothing
 to draw records nothing.

 `extent` is the ATTACHMENT'S size and need not be the target's. `upload` fixed
 the coordinates the interface was laid out in — the target's pixels, which are
 the pixels a `Cursor` arrives in — and cui's `ui_view` maps those onto whatever
 viewport this sets, so a bigger attachment rasterises the same interface at a
 higher density rather than drawing a bigger one. That is the whole of the
 window-density fix: see `Composite`.

 @param extent : `The size of the attachment being drawn into.`
*>
fn void? UiLayer.record(&self, vk::CommandBuffer cmd, vk::Extent2D extent)
{
	if (self.ui == null) return;
	self.pass.record(cmd, extent)!;
}
