# Functions

# Scenes, loading and the window

## three.load(path)

Read a `.glb` or `.gltf`. Nothing is uploaded: this parses the JSON and answers with an Asset that
knows its meshes, their bounds and the file's node tree. A mesh reaches the GPU when a Mesh drawing
it is added to a scene, so loading a 200-piece kit to place twelve costs twelve.

A relative path starts from the first `--script`'s folder — the game's folder when that script is
its `main.js` — so `three.inventory()` paths go straight in. An absolute path is used as it is, and
`..` works. A run with no script (a plain `--mcp`) uses the path as written, relative to where three
was started. A module that wants a path beside itself builds it from `import.meta.dirname`.

Loading the same path twice returns the same asset — unless it was unloaded in between, which gives
a fresh one and makes the old handle throw. Use `asset.instantiate()` for the file's own hierarchy
and `asset.mesh(name)` for one piece of it.

It blocks until the file is read and parsed. A game that loads while it draws wants
`three.loadAsync`.

## three.loadAsync(path)

`three.load` with the file read, the glTF parse and the texture transcode on a worker thread. It
answers with a Promise for the same Asset, which resolves on the first frame after the worker is
done, so a running animation loop keeps its frame time while a big `.glb` loads.

```js
const region = await three.loadAsync('regions/forest_3_4.glb');
scene.add(await region.instantiateAsync());
```

The GPU uploads are not part of it: a mesh still reaches the device when something first draws it,
and `instantiateAsync` / `nodeAsync` are what spread those over frames. Filing the finished asset
happens on the frame it resolves on, and a file with `KHR_implicit_shapes` or `convexHull` colliders
uploads their proxies there, about a millisecond each.

- A path that is already loaded resolves at once with it.
- A path that is still loading shares the load in flight: the file is read once, and both promises
  resolve together with the same asset.
- Several different files load at once, each on a thread of its own.
- A missing or broken file rejects with the sentence `three.load` throws for it.
- The asset is not in the table until it resolves, so `three.unloadUnused()` and disposing a scene
  cannot free it under the worker.
- `three.reset()` rejects every load still in flight, and what their workers read is dropped. The
  JavaScript context closing — the process exiting, or `three.reload()` — waits for the workers and
  drops what they read. A script that only returns leaves its loads running, and they resolve on the
  frames after it.

In a one-shot script there is no frame to protect, so awaiting it costs what `three.load` costs.

## three.merge(root)

`MeshRef.split()` in reverse: every Mesh in a subtree, concatenated into one asset with each one's
transform baked into its vertices. Ten buildings out of a kit are 2,463 nodes because every piece is
a hierarchy of boxes rather than a mesh — merging turns a piece that draws correctly as forty nodes
into the same picture as one.

Two spellings:

```js
three.merge(root)          // every Mesh under root, in root's own frame
three.merge([a, b, ...])   // exactly these meshes, in their shared parent's frame
```

A mesh's transform relative to the frame is the product of the local matrices from the mesh up to,
but excluding, `root` (or the array form's shared parent) — a mesh whose parent is null carries no
ancestor transform to exclude, so it merges in world. That is what makes
`new three.Mesh(three.merge(piece), material)` placed where `piece` was draw the same picture `piece`
did, as one instance instead of however many meshes `piece` was:

```js
const kit = three.load('kit/buildings.glb');
const piece = kit.node('wall_stone');
const material = new three.MeshLambertMaterial();
const wall = new three.Mesh(three.merge(piece), material);
wall.position.copy(piece.position);
scene.add(wall);
```

Skipped, silently: a helper (anything drawing with the line material — `Box3Helper`, `BoxHelper`,
`AxesHelper`, `GridHelper`, `WireframeHelper`) has index pairs rather than triangles, and an
invisible node draws nothing to bake, so `visible = false` prunes the whole subtree under it the
same way rendering does. A subtree with nothing left after that throws — "nothing to merge" — rather
than answering with an asset that draws nothing.

Refused: every mesh must share one material by identity (`mesh.material === mesh.material`, with the
shared default `null` counting as one) and one `variant`. A material is a pipeline and a variant a
row of its table, both chosen once per draw call, and a merge is one draw call — two materials cannot
become one asset, so this throws naming the first two that disagree rather than keeping one and
silently dropping the paint job on the meshes that named the other. `mesh.color` has nowhere else to
disagree from and is not refused: the built-in shading already multiplies a vertex colour attribute
into albedo beside the per-instance one, so each input's `color` bakes into the merged mesh's own
vertex colours instead — a wall merged with a differently tinted door keeps the door's tint.

Interior faces are still there. A wall merged with the window frame sitting inside it is one mesh
with the coincident inside-the-wall faces intact, because a merge is concatenation and nothing
cleverer. `ExtrudeGeometry` is the tool that removes a hole's interior faces by construction, and
stays the answer for a shape that should never have had them; this is the tool for turning a hundred
nodes that already draw correctly into one.

The result is one asset and one draw call per copy, like every other geometry — merging trades
instancing for node count, not the other way round. A piece used a hundred times across a level is a
hundred instances and one draw call whether or not it is merged, because it was already one asset;
what merging removes is the *node*, forty transforms and forty scene-graph entries for forty boxes
that make up one wall, down to one of each. Two different pieces merged into one asset are one asset,
not two — reuse across a level is a question about node count, and merging answers it, never about
which pieces happen to look alike.

`scene.export` writes a merged mesh exactly — real normals and real uvs, not a hull's averaged and
projected ones — and `MeshRef.split()` on it gives the pieces back, cut the same way any merged kit
is: two triangles are in the same piece when they share a vertex, which a merge's own concatenation
never does across two different inputs.

## three.render(scene, camera)

Draw one frame. `camera` is optional and must be `three.camera`.

## three.screenshot(path)

Draw one frame and write it to a `.png`. Answers `{ path, width, height, bytes }` — where it landed,
the image, and the size of the file.

```js
pass.uniforms.channel = 0;
three.screenshot('build/trim_0.png');
pass.uniforms.channel = 1;
three.screenshot('build/trim_1.png');
```

This is the `--screenshot` flag as a verb, and the difference is that a script can take more than one
picture of one run. The flag writes the frame it was told to write on a schedule made of `--frames`
and `--every`, so a script wanting six different images had to arrange for the state of each one to
fall on the frame the flag would capture — a script written around the harness rather than around
what it is doing.

- **It draws the frame itself.** A `three.render()` on the line before is a wasted frame, not a
  required one.
- **What it writes is what the window would show**: the post chain, the interface and
  `three.debug.overlay` are all in the file, at `three.renderSize()`.
- **The path is resolved as `scene.export`'s is:** relative to the first `--script`'s folder, and a
  folder that is not there yet is made.
- Called from inside the animation callback it still happens now, submitting and waiting on its own
  command buffer the way `three.render()` does. That is a device round trip in the middle of a tick.
- Needs a GPU device.

`three.texture(path)` reads one back, which is how a sheet baked through a post pass becomes a map on
a material in the same run. `texture.save(path)` is the other direction for an image that is already
a texture.

## three.stats()

The numbers in the stats section, for the whole scene, with culling off.

The six `...Ms` are the exception: they measure the last frame drawn rather than the scene, so they
move when nothing about the scene has. `gpuMs` is the frame and the other five are what it was spent
on — which is how you find out that a slow scene is slow in the shadow pass.

The five `...Bytes` that are not `textureBytes` or `poseBytes` — `geometryBytes`, `targetBytes`,
`postBytes`, `shadowBytes`, `occlusionBytes` — are memory the renderer owns rather than the scene, so they read the
same whichever scene you ask, and between them they are most of what a three process holds.

## three.scenes

Every scene that exists, as `[{ id, active, held, nodes }]`. `stats().scenes` is the count; this is
what the count is made of.

`new three.Scene()` shows a new world without freeing the one before it, so a script that builds a
scene per `run_script` holds every one of them — a node pool, a physics world and a set of asset
references apiece, drawn by nothing.

`held` says what `three.sceneById(id)` will give you back. True is the same Scene object with its
children intact, and it stays true across `run_script`s. False means no Scene was ever made for it
here — the scene the process starts with reads that way — and `sceneById` mints a handle instead.

`three.disposeInactive()` frees them all without naming any.

## three.sceneById(id)

The Scene for a host id — the one a script built, or a handle onto one nothing here wrapped.

`three.sceneById(s.id) === s` for any scene this runtime built, including one built two `run_script`s
ago, so identity survives the end of the call that made it.

For the other kind — the scene the process starts with — everything that goes through the host works:
activate, dispose, stats, export, background, raycast, pick. But `children` is empty, because those
nodes are the host's and no object was ever made for them. It is a handle, not the tree, and looking
one up flips its `held` to true. `scene.id` is the other direction.

## three.disposeInactive()

Free every scene except the one being rendered, then sweep. The level transition is: activate the
next one, dispose the rest, `three.unloadUnused()` — and this is the last two.

It cannot leave the frame with nothing to draw, because the host refuses to dispose the scene being
rendered, so activate what you are keeping first.

Answers with `{ scenes, assets, meshes, textures, bytes }`. The second half is often zero and that is
right: two scenes over one kit means disposing either frees nothing, and `bytes` counts texture bytes
alone. `stats().geometryBytes` before and after is the other half.

## three.reset()

Give the names back so the same file can run again: every Entity class and Widget the script defined is
disposed (even after its scene is gone), the system registry is cleared and the post chain is dropped.
What a script calls at its top when it is going to be run more than once — under `--mcp`, every
`run_script` of an edited file is one more run of the same names.

It does not free the scene being rendered. `new three.Scene()` then `three.disposeInactive()` is that
half.

A `three.loadAsync` still in flight belongs to the run being reset: its promise rejects, and what its
worker reads is dropped rather than filed.

## three.unloadUnused()

Free every asset no live mesh names, every mesh of a still-used file that nothing draws, and every
texture that goes with them.

Answers with `{ assets, meshes, textures, bytes }`. `meshes` counts pieces given back without their
file, which is what lets a level swap which parts of a kit it places without reloading the kit.
`bytes` is texture bytes — the images that went, not the geometry — so a sweep that freed a hundred
megabytes of vertex streams and no images answers 0; `stats().geometryBytes` is the other half.

`scene.unload()` is this plus emptying the scene, and is what a level transition wants. An asset
loaded but never added has no references either, so it goes too — load the next level after
unloading, not before.

## three.quit()

Close the window and end the process — what an in-game menu's Quit calls, and the only way a game
closes itself.

It returns and the process is still up: the host closes between this frame and the next, because
closing inside the click handler that asked would free the engine that handler is running in. So the
frame already built is the last one shown and a fade-out ending on this call gets to finish — but
nothing after the call is prevented from running either. Treat it as a request, not a return.

No argument and no exit code: a game that closed on purpose succeeded. Escape does the same in the
window, but only under `--debug`, so this one works in every run and escape is not something to ship
a menu on top of. A run with no host loop (a `--frames` batch) takes the request and never acts on it.

## three.reload()

Boot this game again from its own source — the same thing shift+R does in the window under `--debug`.

A new JavaScript context: the animation loop, every handler, every live object and every module the
script imported are gone, and `main.js` runs again from the top.

What survives is the machine rather than the world — loaded assets (`three.load` answers out of
memory, no file is reopened), compiled pipelines (a material rebuilt from the same shader source is a
cache hit, no Slang runs), the camera, and `three.persist`. Physics bodies and the nav bake go with
their scene, which is freed. Materials and textures the old script held handles to are given back —
nothing else would ever dispose them — so `stats().materials` and the images a `three.texture()` made
drop to zero, while an image a resident asset owns stays with it.

It returns immediately and the reload has not happened yet: the host performs it between this frame
and the next. Over `--mcp` that is the point — edit a `.js`, call this, and the next screenshot is of
the edited file. A run with no host loop takes the request and never acts on it.

## three.persist

The one object that survives `three.reload()`, and the whole of what does. Written by the game and
read by the game, carried across as JSON, so what may go in it is what `JSON.stringify` accepts.

Put numbers in it, not handles — a Mesh, a Scene or a body is an index into a pool that is about to
be freed. A value it cannot serialise (a cycle, a Map, a function) is reported on the terminal and
dropped rather than half-kept. Empty on a first boot.

The shape is `if (three.reloaded) player.position.set(...three.persist.at);` plus an animation loop
that keeps `three.persist.at` up to date.

## three.reloaded

False on the first boot of a process and true on every boot after a `three.reload()` or a shift+R
under `--debug`. The only way a script can tell the two apart, and what decides whether
`three.persist` means anything.

## three.inventory()

Every `.glb` and `.gltf` under the first `--script`'s folder, described without loading any of it:
`[{ path, triangles, nodes, skins, meshes: [{ name, triangles }], animations: [name],
markers: [{ name, piece, position }], bounds: { min, max } }]`.

Read out of the JSON chunk, so it is cheap on a kit of any size — ask this before `three.load` to
find out what is worth loading. `path` is what `three.load` wants. Empty when three was started with
no `--script`.

A marker is a leaf node with no mesh — the empty a kit author drops where two pieces are meant to
meet, the same way a Blender kit ships a connection point. `piece` is the top-level node the marker
sits under (empty when the marker is itself top-level) and `position` is in that piece's own frame —
the same one `asset.node(piece)` hands back — so an agent can read where a kit's pieces are meant to
join before it loads anything.

## three.readText(path)

A text file, as a string — and `three.readJSON(path)` is the same file parsed. The third thing that
lives beside a game's `.glb` and `.png`: the level list that places
a kit, a table of stats, a dialogue script. A file a person edits in the repo, beside the kit it
names, that ships with the game.

```js
const kit = three.load('kit/buildings.glb');
for (const [piece, x, y, z, turns] of three.readJSON('levels/lumbridge.json') ?? []) {
  const m = kit.mesh(piece);
  m.position.set(x, y, z);
  m.rotation.y = turns * Math.PI / 2;
  scene.add(m);
}
```

This is `three.load`'s door with nothing loaded through it, so the path is resolved the same way:
relative to the first `--script`'s folder, absolute as it is, and the paths `three.inventory()`
hands back go straight in.

`three.writeText(path, text)` is this door the other way — see below.

A file that is not there answers null rather than throwing — `three.save.readText`'s answer and not
`three.load`'s — because "no level here yet" is a question an editor asks rather than a failure. A
file over 4 MB throws, and so does one whose bytes are not UTF-8: this reads text, and a `.glb`
opened by mistake says which verb it wanted.

## three.writeText(path, text)

A text file written, and `three.writeJSON(path, value)` is the same file
stringified — `JSON.stringify(value, null, '\t')`, so a level list saved this way is a diff worth
reading. `three.readText`'s door the other way: the level list a script builds has to land somewhere
that ships with the game, and until this existed the only somewhere was
`<application data>/three.c3/<slug>`, which is not where the kit is and not what a person commits.

```js
three.writeJSON('levels/lumbridge.json', rows);
const rows2 = three.readJSON('levels/lumbridge.json');
```

The path is resolved as `three.readText`'s is, so a level list lands where it is read back from.
Anywhere on disk can be written.

Answers the path it actually wrote to, the same way `scene.export` answers with `path` — useful when
a caller built the path and wants to show a player, or a log, where it landed.

A folder on the way that is not there yet is made, as `three.save` makes its own: the first save into
a fresh `levels/` is the ordinary case rather than a mistake. `scene.export` does the same.

The same 4 MB `three.readText` stops at bounds this too: a file this writes has to be a file that
reads back, and a second, larger limit would make that false.

## three.writeBytes(path, bytes)

A binary file written, with `three.writeText`'s path rules: relative to the first `--script`'s
folder, absolute as it is, and a folder on the way is made. `bytes` is any typed array or an
`ArrayBuffer`. Answers the path it wrote to. Up to 64 MB.

## three.readBytes(path)

A binary file, as a `Uint8Array` the caller owns, or `null` for a file that is not there — the same
path rules and the same 64 MB as `three.writeBytes`. `three.save.readBytes` is the save-slot door;
this one reads and writes beside the game, the way `three.readText` does.

```js
three.writeBytes('regions/r_0_0.bin', new Uint8Array([1, 2, 3]));
const back = three.readBytes('regions/r_0_0.bin'); // Uint8Array [1, 2, 3]
```

`field.save(path)` and `three.Field.load(path)` go through this door, and `new three.Field({ center })`
and `new three.TerrainGeometry({ center, colors })` are the other options a region's ground takes —
see Field and TerrainGeometry in `docs/classes.md`.

## three.level

A placement list over a kit — a piece and a transform per row, read with `three.readJSON` and
written with `three.writeJSON`:

```json
{
  "kit": "kit/buildings.glb",
  "rows": [
    { "id": "wall_1", "piece": "wall_stone", "position": [0, 0, 0], "rotation": [0, 0, 0] },
    { "id": "wall_2", "piece": "wall_stone", "position": [3, 0, 0], "rotation": [0, 1.5707963, 0],
      "snap": { "to": "wall_1", "side": "+x", "axes": { "z": "min" } } }
  ]
}
```

`kit` is the default asset path, in the form `three.load` takes; a row may carry its own `"asset"`
to place a piece from another file. `piece` is a node name the way `asset.node(name)` takes it, and
`id` is a string unique within the file — a duplicate, or a `snap.to` naming no earlier row, throws.
`extras` is optional: an object merged over the piece's own glTF extras onto `object.extras`, a
`null` value taking one of the piece's keys away; `three.level.save` writes back only what differs
from the piece, so a kit that changes a tag reaches every row that did not override it.
`position` and `rotation` are what the object's own properties read back as after placement, always
present; `scale` defaults to `[1, 1, 1]`. `nth` is optional: a whole number from 0 that picks among nodes sharing
`piece`'s name (`asset.node(name, { nth })`) — a scene exported from Blender repeats one name over hundreds of
nodes, and the editor's *Import scene* writes it so each row builds its own node. `visible: false` is optional too, and places the row hidden — it stays a row, saved and editable, but is not drawn. `snap` is optional: `{ to, side, axes }`, exactly what
`object.snapTo`'s three arguments take, and a freehand row — no `snap` — never moves on its own.

A `.glb` bakes geometry in, so re-exporting a kit does not move a level built from it — and a
transform alone bakes the *placement* the same way, one level up: re-export the kit with a taller
wall and the storey snapped on top of it stays where it was. So a row placed by a snap carries the
snap, not just where it landed. `three.level.load(path, parent)` takes the written transforms as
they are and asks nothing, which is what makes a saved level exactly reproducible. Pass
`{ refit: true }` to replay every snapped row's `snapTo` instead, in file order, against the kit as
it is now — the wall regrows, the storey lifts with it — while a freehand row is left exactly where
the file says either way.

- `three.level.load(path, parent, options = {})` — reads the file, places every row under `parent`,
  and returns a `Level`. `null` for a file that is not there, like `three.readJSON`. `{ physics: true }`
  places every piece with its kit's colliders (`asset.node(piece, { physics: true })`), so the level
  collides and `scene.export` writes them back. `{ materials: true }` places them with the kit's own
  materials, so alpha cut-outs and two-sided faces draw and export as the kit has them. Rows
  `level.add` places later follow both (`level.physics`, `level.materials`).
- `three.level.save(path, level)` — writes `level` back, each row's transform read fresh off its
  object. Answers the path it actually wrote to.
- `three.level.create(kit)` — an empty `Level`, for an editor that starts from nothing.

```js
const scene = new three.Scene();
const level = three.level.load('levels/lumbridge.json', scene);
const wall = level.objects.get('wall_2');
wall.position.x += 0.3;
three.level.save('levels/lumbridge.json', level);
```

`scene.export(path)` is still how a finished level becomes a `.glb` — `three.level` is the file that
placed it there in the first place, and the one an agent or a person keeps editing afterwards.

## scene.export(path)

Write the scene to a `.glb`. Answers with `{ path, meshes, entries, materials, images,
compressedImages, nodes, instances, batches, skipped, shaded, bakedImages, bakedColors, layers,
markers, colliders, bytes }`. A folder on the way that is not there yet is made, as
`three.writeText` makes one.

It writes the Scene it is called on, whether or not that is the one being rendered, with that
scene's own lights; the camera is the renderer's one camera. Exporting leaves the active scene as it
was, so a level built off screen can be saved while another one runs.

**Options** (all optional):

- `root` — an object in this scene. Only its subtree is written, the root at its world transform,
  and the report counts only it.
- `camera: false`, `light: false` — leave the scene's camera or lights out of the file.
- `extras` — an object written as the file's own root `extras`, which `asset.extras` reads back.
- `flatten`, `bake`, `textures` — below.

**Extras and markers.** Every object's `extras` goes into the file on its node, any JSON value, and
`instantiate` reads it back onto `object.extras`. Copies with different extras are separate instanced
nodes, each carrying its own. A childless empty — a spawn, an area, a placed piece's marker — is
written as a node that draws nothing, at its placement, with or without extras; `markers` counts them.
A group whose children all dropped out is still dropped, unless it has extras. An empty a
`{ lights: true }` or `{ camera: true }` instantiation read the scene's light or camera off is left
out while that light or camera is written, so a round trip does not grow a second `sun`.

**Colliders.** A collider the file stated and `instantiate({ physics: true })` placed goes back as the
file stated it — mesh, convex hull, box, sphere, capsule or cylinder, trigger and physics material —
on the node that carries it: the drawing for a mesh or hull, the instanced node for copies (one
collider, which every copy gets back), the node itself for a shape. A collision-only proxy is never
a second collider. A solver body with no file behind it is written as the solver holds it, and a
terrain the solver holds as a heightfield goes out as a mesh collider over its own mesh. Collider
identity is part of the batch key. `colliders` counts what was written. A file's collision filter
goes back on its collider unchanged, one filter per distinct set of systems: the solver has no layers
to apply it, so it passes through.

**Lights** are written in the importer's units, Blender's Watts: a sun of intensity `i` as `i·π`, a
point light as `i·4π²`. The importer divides by the same, so a round trip is exact.

`{ textures: 'ktx2' }` writes generated textures as BC7 KTX2 with a mip chain instead of PNG — the
format `three.texture` loads seventeen times faster at a quarter of the VRAM. A texture that came
from a file is copied unchanged whichever way you ask, so this only costs anything for pictures the
scene made: a `DataTexture`, a bake, or a script-layer image. `compressedImages` says how many were
actually written that way, which can be fewer than `images` — an encode that refuses falls back to
PNG rather than failing the export.

`{ textures: 'basis' }` is the one another program reads. BC7 is declared under our own
`CUSTOM_texture_ktx2`, so a Blender importer or another engine handed one of those files declines
it; `basis` writes ETC1S under `KHR_texture_basisu`, which every glTF toolchain implements, at
about a fifth of BC7's size. What it costs is quality — it is visibly lossy where BC7 is nearly not
— and a little load time back here, since no device samples ETC1S and the loader maps every level
to BC7 before it can upload one. That mapping is block arithmetic rather than an encode, and
`three.load` runs the whole file's images across every core before the first material asks for one,
so a scene of sixty 1024x1024 images spends about a second on it rather than the four it cost one
image at a time. So it is for a file leaving the engine. `'png'` stays the default, and anything
else throws.

`{ textures: 'uastc' }` is the same `KHR_texture_basisu` at near-BC7 quality: UASTC 4x4 blocks, Zstd
supercompressed, about four times ETC1S's size, transcoded to BC7 or ASTC at load without a decode.
It is the one for a mask. Every compressed kind is written in the texture's own colourspace, so a
`Field.mask` (`srgb-linear`) goes out as a linear KTX2 and reads back as data, not colour. A
1024x1024 mask with its mip chain encodes in about 0.1 s.

**BC7 and ETC1S are build steps.** BC7 encoding searches per block and saturates every core, and a single
2048x2048 texture still takes around half a minute. A scene with twenty of them is minutes, not
seconds. Do it when you ship a level, not when you save one.

Whichever is written is declared in `extensionsRequired`, so a glTF reader that does not know it
refuses the file rather than rendering the materials untextured. Which name that is follows the
bytes and not the mime type: both families arrive as `image/ktx2`, and a BCn image labelled
`KHR_texture_basisu` — or a Basis one labelled `CUSTOM_texture_ktx2` — is worse than an undeclared
file, because a reader acts on the name. An image copied through from a `.glb` that already carried
one keeps the extension it arrived under.

One mesh per unique (asset, mesh), so a thousand walls from one kit are one mesh in the file exactly
as they are one draw call in the frame.

Sibling copies of one shape become a single node carrying an array of transforms —
EXT_mesh_gpu_instancing, which any glTF reader can place — with a `_COLOR_0` array holding each
copy's `mesh.color`, so a scene of many colours reloads as the one draw call it drew as. `batches`
counts the nodes written that way.

- A copy with no sibling drawing the same shape keeps its name and its own material, and groups are
  never collapsed. Node names survive, and a mesh takes the name of the node that draws it when exactly
  one node does — a shape several nodes share keeps its geometry's name instead, since one name cannot
  stand for all of them, and what the shape was is kept beside it either way in `extras.geometryName`.
  So a kit written this way is read back with `asset.node(name)`, one named Group per piece, and with
  `asset.mesh(name)` for the pieces that are a single mesh.
- Siblings sharing a shape but not a material do not batch: a colour travels per copy in `_COLOR_0`,
  but a texture, a blend mode and a layer stack have no per-copy channel.
- Copies made with `asset.instantiate()` are not siblings — each arrives in its own group — so they
  do not batch. Pass `{ flatten: true }` to batch every copy of a shape in world space instead,
  giving up the hierarchy and the copies' names to do it.

Images are written once and shared across every file they came from. The path is resolved as
`three.load`'s is.

Helpers and hidden subtrees are not in the file (`skipped` counts them), and a ShaderMaterial is not
either, because it is a Slang pipeline and glTF describes surfaces rather than programs — those
meshes export with the base colour and texture their geometry carries, and `shaded` counts them.

Pass `{ bake: true }` to get the shaders back. Each ShaderMaterial body is run over its own mesh's uv
layout and read off the device, so what the frame showed reaches the file: a `baseColorTexture` where
the answer varies across the surface, a `baseColorFactor` where it turns out to be one colour, and
`alphaMode` MASK where the body discards, so leaves and netting come back as the shapes they cut.
Without it, a scene whose character is thirteen shaders exports as a correct scene in a single grey —
the tell is nine materials all carrying the same `baseColorFactor`.

- `bakedImages` and `bakedColors` count the copies it managed; whatever is left is still in `shaded`,
  since a mesh with no uvs has no layout to rasterise into.
- `true` bakes at 512 texels a side; a number picks another, 16 to 4096.
- The cost is one render, one readback and one PNG per bake, and a body reading `s.position` needs one
  per node rather than one per shape. On a 2909-copy scene of world-space shaders that is 308 images:
  14 MB at 256, 22 MB at 512, 44 MB at 1024, against 9.4 MB with no shading at all.
- It is unlit on purpose — a viewer lights what it loads, and a baked-in sun would land twice — and it
  needs a GPU, which the rest of export does not.
- A bake never splits a batch, so copies inside an instanced node share their batch's answer.

Material layer stacks are the exception to that last part. A mesh loaded from a `.glb` carrying
`CUSTOM_materials_layers` is written back with the stack it came in with; a `three.LayeredMaterial`
built in a script is written from the description it was constructed with. Its images are copied
from the files they were loaded from — `three.texture(path)` keeps the path, `asset.imageAt()` and a
mesh's own maps the file they are in — so a KTX2 stays the KTX2 it was and a PNG the PNG; only a
generated picture (a `DataTexture`, a `Field.mask`) is read back off the device and encoded. Either way the stack survives, and `layers` counts the records. The `COLOR_0` a VERTEX_COLOR
mask reads goes into the file beside them. A script stack takes precedence when a mesh has both,
because that is what the frame drew with, and changing a layer's map or animated tint after
construction is picked up — the export reads live samplers and uniforms.

The scene around the meshes goes too: the camera as a glTF camera and every light as a
KHR_lights_punctual directional light, each on its own node, so the file opens framed and lit the way
three had it. The ambient floor has no glTF equivalent and is the one thing lost. Materials carry
`side` as `doubleSided`, `repeat` and `offset` as KHR_texture_transform — which an import reads back
onto the same two properties, so a tiling survives the round trip — and the normal, occlusion,
emissive and metallic-roughness maps, each with that same transform, beside the metalness and
roughness the map multiplies. A material out of a file keeps the file's name, and an image the file's
name for it. Its `CUSTOM_materials_layers` goes back as the file stated it even when it holds only a
`base` height map and bump, which is how a material's relief travels. Two of a file's materials stay
two however alike they are, and copies of one material stay one. Reflectance is not written and does not need to be — glTF fixes a dielectric's F0 at 0.04, which is
what an import applies, so a material that came in at 0.5 comes back at 0.5. Lines are not written yet.

## three.renderSize()

`{ width, height }` of the offscreen image — what `pick()` counts in and what a returned PNG is.
`three.window` is how big the window showing it is, and the two are free to differ.
`three.setRenderSize(width, height)` moves this one.

## three.setRenderSize(width, height)

Pin the render size instead of letting it follow the window.

By default the offscreen target tracks the window's drawable — drag an edge, call
`three.window.resize`, go fullscreen, and the picture moves with it. This is the escape hatch, and the
reason for it is performance: a target below the window is upscaled to fill it, which is the
render-scale slider a settings screen has. `three.setRenderSize(null)` gives the follow back.

After it, `three.renderSize()`, the PNG a screenshot returns and the coordinates `scene.pick(x, y)`
counts in are all the new size, and a post chain's images are rebuilt at it.

Returns true when it has already happened and false when it is queued. Called from inside the
animation loop it takes effect between that frame and the next, because the images it frees are the
ones that frame is drawing into — the same deferral `three.reload()` and `three.quit()` use. Called
from a booting script or an MCP tool call it is immediate, so the very next screenshot is the new
size. Either way, read the size back on a later frame rather than on the next line.

A size the device will not allocate throws, and the old target is still there and still being drawn.
A run with no host loop never performs a queued one. Sizes are 1 to 16384 a side.

Pinning a size clears `three.window.renderScale`, and setting a scale gives the follow back. The two
are answers to one question — how many pixels — and a game wants the scale: a pinned number is wrong
the moment the player drags the window or presses the fullscreen key.

## three.configure(options)

What a game declares about itself, at the top of `main.js`:
`{ title, fullscreen, maxFps, renderScale, saveDir }`. Every key is optional and anything left out is
left alone.

```js
three.configure({ title: 'Wumpa Quest', fullscreen: false, maxFps: 60, renderScale: 1, saveDir: 'wumpa-quest' });
```

There are no command-line flags for these — a player never sees a command line, and a settings screen
has to change the same things at runtime — so `title`, `fullscreen`, `maxFps` and `renderScale` are
live properties on `three.window` as well, and this is the one call that sets them before the first
frame.

`saveDir` is boot-only and has no property beside it, because moving it mid-run would strand
everything already written. It is a folder name and not a path; a separator in it is refused.

Returns `{ title, fullscreen, maxFps, renderScale, saveDir }` as they stand after the call, so a boot
log can print one accurate line. Under `--headless` the window half is remembered and does nothing.

A settings screen is the three of them together — `renderScale` halves the pixels, `maxFps` halves the
frames, and both are read back from `three.window` so the sliders open where the game actually is:

```js
const settings = three.save.read('settings') ?? { renderScale: 1, maxFps: 60, fullscreen: false };
three.configure(settings);

function applyGraphics(next) {
	three.window.renderScale = next.renderScale;   // 0.5 is a quarter of the pixels
	three.window.maxFps = next.maxFps;             // null for the display's own rate
	three.window.fullscreen = next.fullscreen;
	three.save.write('settings', next);
}
```

## three.save

Read and write the game's own save folder — the one place a script may write outside its assets
directory.

- `write(name, value)` / `read(name)` — JSON.
- `writeText(name, string)` / `readText(name)` — a string.
- `writeBytes(name, bytes)` / `readBytes(name)` — a Uint8Array.
- `list()` — every save in the folder. `remove(name)` deletes one, answering false for a slot that
  was not there.
- `path` — where the folder actually is, or null when nothing has named one.

The folder is `<application data>/three.c3/<name>`, named by `three.configure({ saveDir })` or taken
from the first `--script`'s folder's name: `~/Library/Application Support` on macOS, `%AppData%` on
Windows, `$XDG_CONFIG_HOME` or `~/.config` elsewhere. Deliberately not the cache directory the
compiled shaders go in — a disk cleaner may empty that one.

A save is a name, not a path: letters, digits, dash, underscore and dot, at most 64, not starting
with a dot. There are no subdirectories and no way to leave the folder, so `'a/b'` and `'../escape'`
throw rather than resolving.

Reading something never written answers null rather than throwing, because that is every game's first
run, and `list()` is `[]` before a folder has even been named, so a load menu needs no guard. A
`--mcp` run with no script has no folder to be named after: saving there throws until
`three.configure` names a folder.

## three.window

The window: `width`, `height`, `scale`, `resize(width, height)`, `title`, `fullscreen`, `maxFps` and
`renderScale`.

`width` and `height` are device pixels, read off the drawable so they stay current through a live
resize drag; `scale` is device pixels per logical point — 1.0 on an ordinary display, 2.0 on a retina
one. `resize` takes those same device pixels, so asking for a size and reading it back agrees, and it
answers with whether there was a window to ask.

`title` is writable at any time — `three.configure` names it at boot and this is what a level change
or a pause menu uses — and reads back what was last set even under `--headless`.

`maxFps` is the most frames a second the loop will present, or null for no cap. It is a cap and not a
rate: every frame is vsynced regardless, so a number above the display's refresh rate changes nothing,
and one below it makes the loop sleep out the rest of each frame — a game that fills the GPU at 144Hz
is a game that could fill a third of it at 48, and the fan hears the difference. It takes effect on the
next frame. Null, 0 and Infinity all lift the cap; anything else has to be a number between 1 and
1000. A settings screen wants it beside `three.setRenderSize`: one halves the pixels, the other halves
the frames. Under `--headless` it is remembered, and the server loop paces its ticks by it so a
callback sees the same rate either way.

`renderScale` is the share of the window's device pixels the picture is drawn at — 0.25 to 2.0, and 1
by default. It is the other half of `maxFps` and the first thing a settings screen reaches for: one
halves the frames, this halves the pixels, and on this engine's Evil Forest scene 0.75 and 0.5 are
worth about a third and about half of what the frame costs the card. Unlike `three.setRenderSize` it
is a ratio rather than a resolution, so a window drag, a fullscreen key or a move to a display of
another density all keep it — the target follows the window at `scale x` its pixels, which is the one
of the two a game can ship. Setting it gives the follow back if a size had been pinned, and
`three.setRenderSize(width, height)` clears it in return; `null` and 1 both mean full resolution, and
anything outside the range throws. The interface is laid out in the target's pixels, so it scales
with the picture and is upscaled along with it — a tool window that wants a sharp menu bar over a
cheap picture should leave this at 1. Under `--headless` there is no window to take a share of: it is
remembered and changes nothing.

`fullscreen` is a request in both directions: macOS animates into its own space over about half a
second, a Wayland compositor answers with a configure some frames later, and an X11 window manager
may refuse outright. Read it back on a later frame.

The picture follows the window: the offscreen target moves to the new drawable, so resizing or going
fullscreen renders more pixels rather than stretching the ones there were, and `three.renderSize()`,
the PNG a screenshot returns and the coordinates `scene.pick(x, y)` counts in all move with it. The
interface is laid out in those same pixels and is re-laid-out along with them, so a maximised window
gets a full-size menu bar and panels rather than ones sized for whatever the window opened at.
`three.setRenderSize` pins it when a game wants a render scale of its own, and resizing past a pinned
size says so in the run's warnings.

Resize is a request, not a setting: the new size turns up on a later frame rather than on the next
line, so read `three.window.width` back from inside the animation callback.

On Wayland the size never reads back — the surface answers "whatever the swapchain asks for" — so the
drawable stays what the process booted at and the compositor scales it. X11, macOS and Windows track
it. Under `--headless` sizes are zero, `fullscreen` is false and `resize` returns false.

## three.nextFrame()

A promise that resolves after the next frame has been drawn.

`await three.nextFrame();` in a script is how it waits for what it just changed to reach the screen — a screenshot taken straight after `scene.add` would otherwise see the old frame. Every waiting promise resolves together when the frame ends, so awaiting it twice in a row is two frames.

```js
scene.add(mesh);
await three.nextFrame();      // the frame is drawn here
```

## three.clipboard

The system clipboard, as text.

- `three.clipboard.write(text)` puts a string on it, for a ctrl+c handler.
- `three.clipboard.read()` answers with what it holds, and `''` when it holds no text.

`read` asks whichever program owns the clipboard and waits for its answer. Where there is no system clipboard (headless, or a process with no window) both work on a clipboard kept inside the process, so a copy and paste inside one script still round-trips.

## three.budget

How long this script may run before the interrupt stops it, in milliseconds. 30,000 by default
through `run_script` and 5,000 everywhere else — a tool call is already asynchronous to whoever made
it, where a window is somebody watching a frame.

Raise it to simulate, not to build: five seconds is generous for assembling a scene and short for
stepping one. Raising it applies to the run that raises it, because a script does not know it needs
longer until it is already running.

Ten minutes is the ceiling and asking for more clamps rather than throws; zero or negative throws,
because there is no way to turn the interrupt off. It does not reach the animation callback, which
keeps its own 100 ms so that one slow frame is a stutter rather than a hang.

## three.budget (a COLD scene build over the budget)

A `run_script` that rebuilds a scene from scratch can still run past 30,000 ms, and the error names
the fix.

On a fresh `--mcp` backend the first build pays for shader compiles and texture uploads that a warm
(`--script`-preloaded) backend already did, so it can cross the budget even when the same script
returns in time on a second call.

The fix is one line at the top of the script, before any build: `three.budget = 60000;`. Better
still, preload the scene so the build runs outside the budget — launch the backend with
`--script scenes/mine.js` and let `run_script` move the character rather than rebuild it. Reading
`three.budget` back answers the current limit.

## toJSON() / toString()

What `JSON.stringify` sees, and therefore what comes back in the `value` field when you return an
object from a script. Objects report their name, transform and children; a Vector3 reports
`[x, y, z]`; a ShaderMaterial reports its fragment and uniforms.

# Measuring and placing

## object.align(axis, edge, at)

Move an object along one axis until one face of its box sits at a coordinate. The verb that replaces
arithmetic on a hand-copied size table.

```js
piece.align('y', 'min', 0);       // stand it on the ground
piece.align('z', 'max', 10);      // front face at z = 10
```

- `edge` is `'min'`, `'center'` or `'max'` — which of this object's faces to put there.
- Everything is in the parent's frame, which is the frame a script writes positions in, and it works
  before `add()`.
- Only `position` moves. Rotation and scale are inputs to where the box is, so set them first — a
  quarter-turned piece is measured turned.

## object.snapTo(other, side, axes)

Put this piece on one side of another one, touching. The verb a kit is built with, and the one that
replaces a size table.

```js
lean.snapTo(hall, '+z', { x: 'center', y: 'min' });
tiles.snapTo(course, '+y', { gap: -0.05 });
```

- **An axis nobody names does not move.** A piece straight off the loader stands at the origin, so
  `lean.snapTo(hall, '+z')` on its own lands it at x = 0 — name the other two axes, or know why not.
- `side` is exactly one of `'+x'`, `'-x'`, `'+y'`, `'-y'`, `'+z'`, `'-z'`: which side of the other
  object this piece goes on. `'+z'` puts this box's min face on that box's max face, `'-z'` the
  mirror of it. One direction names both faces, which is why the verb reads as a placement rather
  than a puzzle. Anything else that is a string is tried as a marker name instead — see below — and
  anything that is not even a string is refused with the six faces listed.
- **Or the name of a marker both pieces carry**, for a mating surface that is not one of the six
  faces — two roof slopes meeting along a pitch, where the boxes overlap by the slab's thickness and
  neither piece has a face for the other to touch. A marker is a leaf node with no mesh: the empty a
  `.glb` kit ships for a connection point, the same way a Blender kit does, or a plain `Object3D` a
  script named by hand. `slope.snapTo(other, 'ridge')` finds the descendant named `ridge` in each
  piece and moves this object so the two markers' world positions coincide. **This never rotates** —
  set `rotation` first, exactly as before a box snap — and since the two markers decide all three
  axes, `axes` and `gap` are refused rather than silently ignored; offset afterwards with
  `position.x += ...`. A marker missing from either piece is refused with the marker names each piece
  actually has.
- The other two axes take one word for both faces — `'min'`, `'center'`, `'max'` — or the long
  `{ mine, theirs, offset }`, whose defaults are `min` against `max`. A post centred on a corner is
  `{ x: { mine: 'center', theirs: 'max' } }`.
- `gap` is a distance along the side, with `row`'s sign: positive leaves a gap, negative laps the
  pieces over each other, which is what a course of roof tiles is. It defaults to `0`, touching.
- Naming the side's own axis is refused — the side already said what that axis does — and so is a
  key that is not `x`, `y`, `z` or `gap`.
- The frame is not a choice. Siblings are measured with `boundsInParent()` in the frame they share;
  two objects under different parents are measured with `boundingBox()` in world space and the step
  is converted back into this object's own frame, which is exact whatever the ancestors are — a
  non-uniform scale and a rotation that is not a quarter turn included, because a translation goes
  through any invertible frame exactly. The world path needs both objects in a scene, costs two host
  calls where the sibling path costs none, and puts world-axis faces of world-axis boxes together:
  for a turned piece that is a looser box than the sibling path reads.
- Returns this object, so placements chain.

## object.alignTo(other, axes)

Flush with another object without touching it — a chimney on a ridge, a sign centred on a door. The
half of placing that a side would be a lie about.

```js
chimney.alignTo(ridge, { x: 'center' });
```

- One entry per axis, `x`, `y` or `z`, spelled exactly as `snapTo`'s: one word for both faces, or the
  long `{ mine, theirs, offset }`.
- **An axis nobody names does not move**, which is what makes this safe to reach for after a piece is
  already standing on the floor. A call that names no axis at all is refused rather than obeyed.
- There is no `axis`/`mine`/`theirs`/`offset` at the top level and no `world`: name the axes, and the
  frame is chosen the same way `snapTo` chooses it. A key it does not have is refused by name rather
  than quietly doing a default.
- For a placement that touches, this is the wrong verb — `snapTo(other, '+y')` says it in one word.

## object.row(axis, pieces, options)

Place pieces edge to edge along one axis — a wall run, a floor, a fence line. The commonest thing a
kit is asked for, and the one a script otherwise writes as a loop over a step it measured itself.

```js
wall.row('x', panels, { at: -3 });      // butted, from x = -3
fence.row('z', posts, { gap: 1.4 });    // spaced, from where the first post already stands
```

- **The step is measured from each piece**, never assumed, so a run of pieces that are not all the
  same size still closes up, and a piece turned a quarter turn steps by the side it now presents.
- `at` is where the run's low face goes. Left out, the run starts at the first piece's own low face —
  "these follow that one".
- `gap` is added to each measured step: `0` butts the pieces, a negative one laps them over each
  other (a course of roof tiles), a positive one spaces them (a fence).
- Only the run axis moves, and a piece that is not a child of this object yet is added to it.
- On the parent because a run has a cursor and the cursor belongs to whoever owns the sequence. The
  other half — "put me after that one" — is already one `snapTo` call. For a run that grows the
  other way, reverse the list.

# Spatial queries

## three.query.sphere(centre, radius, into)

Every drawable node whose bounding box reaches within `radius` of a point.

With no third argument it answers with an Array of objects; with a `three.query.buffer(n)` it fills
that and answers with a count, which is the form to use in a loop.

A broad-phase answer: the test is against each node's box, so something whose box reaches and whose
triangles do not is included. Invisible nodes are left out, as they are for picking.

## three.query.box(box, into)

The same, for a Box3, a `{ min, max }` or a flat `[minX, minY, minZ, maxX, maxY, maxZ]`.

## three.query.buffer(capacity)

A reusable answer for the flat form of every query verb. Make it once, outside the loop.

It holds `.handles` (an Int32Array of index/generation pairs), `.count`, `.full` — true when the query
filled it, which means there may be more — and `.objects()`, which resolves them all in one walk of
the scene. A script that only wants to count what is nearby never has to resolve anything, which is
most of why this shape exists.

## three.query.raycastAll(origin, direction, options)

Every node a ray hits, not only the nearest — shooting through a window, listing what is behind what,
a laser that stops at the first solid thing rather than at the first thing. Options are
`{ maxDistance, limit }`.

Not sorted by distance: sorting means holding every hit before answering, and a caller who wants the
nearest should call `scene.raycast`, which is cheaper than sorting because it can stop walking.

## three.query.sweep(from, to, options)

Move a sphere or an upright capsule from one point to another and report the first thing it touches,
or null.

`{ radius }` alone is a sphere; adding `{ height }` makes it a capsule that tall overall; `{ ignore }`
leaves objects out, taking an object or an array of them and leaving each one's whole subtree out.

The hit carries `fraction` — where along the motion it happened — so the safe position is
`from + (to - from) * fraction`.

This is the same narrow phase `three.moveAndSlide` is built out of, so a wall this reports and a wall
a character slides along cannot be two different walls. There is no orientation argument: everything
this is for stands up.

A sweep that starts touching a surface — `from` and `to` the same point included — reports it at
`fraction` 0 when the motion pushes into it, or always for no motion. It measures distances to triangles,
so a capsule wholly inside a collider, with no surface within its radius, comes back null. Ask
`three.query.overlap` whether a point is clear.

## three.query.overlap(centre, options)

The first thing an upright capsule centred at a point already overlaps, or null — the narrow-phase
answer to "is this spot free", where `three.query.sphere` is the box test.

```js
const probe = { radius: 0.3, height: 1.8 };
const hit = three.query.overlap([x, 0.9, z], probe);
if (hit?.object?.extras.water) tile.water = true;
```

`{ radius, height, ignore }` mean what they mean to `sweep`, and the hit has the same shape:
`{ name, object, point, normal, distance, fraction }`, with `distance` and `fraction` 0. It looks at what
a sweep looks at — the spatial index, minus `blocks = false` objects and the `ignore` subtrees — and it
is exact for both kinds of collider:

- **A surface within the radius of the capsule's axis**, triangle by triangle, the test `moveAndSlide`
  pushes out by. That is all a mesh collider is, so a capsule inside a closed mesh with no face in
  reach is clear of it. Touching counts.
- **Inside a proxy**, when no surface is in reach. The proxy an implicit shape or a convex hull gets
  from `instantiate({ physics: true })` is a closed convex solid, so a probe wholly inside a box
  collider — a tile under a water volume — overlaps it.

The nearest surface is the answer, and a proxy only when no surface is in reach. `normal` is the way
out — from the surface towards the axis, or out through the proxy's nearest face — and `point` is on
that surface. For every collider at one spot, call it again with what it found in `ignore`, up to
eight.

## three.moveAndSlide(position, motion, options)

The character controller. Sweeps a capsule from `position` by `motion`, slides along whatever it hits,
climbs a ledge under the step height, and answers with
`{ position, remaining, grounded, slope, ground, hit, normal, stepped, slides, floor, groundVelocity }`.

Options are `{ radius, height, step, slope, skin, snap, ignore }`:

- `height` is the whole capsule.
- `step` is how high a ledge may be.
- `slope` in degrees is the steepest ground that still counts as ground.
- `snap` is how far the floor may drop under the feet in one frame and still be walked down rather
  than fallen off.

It integrates nothing: gravity, the velocity and the jump are yours. A frame is
`three.moveAndSlide(where, [vx * dt, vy * dt, vz * dt], opts)` followed by copying `r.position` onto
whatever you are driving. It is kinematic and touches no rigidbody.

**Draw the feet on `floor`, not on the capsule.** `floor` is the walkable ground straight below the
capsule's axis, or null in the air. The capsule's own bottom, `position.y` minus half the height, rests
on its `skin` and, on a slope, on the side of its hemisphere: on the Evil Forest's ground that is 2 cm
of daylight under a standing character and 5 cm on its steeper patches. Over a ledge's rim or a crack,
where nothing walkable is under the axis, `floor` is the height the capsule is resting at, so the feet
stay on the lip. Keep feeding `position` back into the next call — `floor` is for drawing, and a
capsule placed on it would start every move inside its own skin.

Pass the character's own object as `ignore`, and pass the Group rather than one mesh out of it:
`ignore` leaves the object's whole subtree out, so a character built from a body, a head and four
limbs does not collide with its own chest. It takes an array too, for up to eight things — a ninth
throws rather than being silently dropped. It is per call; a thing that should never be collision
geometry for anybody is `object.collides = false`.

### What one call costs, on a terrain

**The cost is the geometry near the capsule, and almost nothing else about the call.** One call is
about four sweeps over one gathered list of triangles, so the number that decides everything is how
many triangles a metre of your level has in it and how many of them are collision geometry.
`three.stats().sweep` is the reading; `stats().colliders` is the cause.

Measured on the Evil Forest — a 1.2 M-triangle Blender level, 2116 calls over a 1 m grid of its
walkable area with an 8 cm step:

| the scene | mean | p95 | worst |
| --- | --- | --- | --- |
| the file says what collides (122 colliders) | 1.24 ms | 6.99 ms | 30.8 ms |
| every drawable mesh collides (580 colliders) | 3.95 ms | 21.8 ms | 67.8 ms |
| five metres above all of it | 16 µs | | |

The 8.32 µs quoted under `three.moveAndSlideAll` is the *call's* own overhead, measured against a
scene of a few boxes: what the crossing and the result object cost, not what sweeping a forest costs.
On a level the level is the whole of it — which is why `asset.instantiate(name, { physics: true })`
is the first thing to reach for and `object.collides = false` is the second.

## three.batch(objects, options)

A Float32Array-shaped bulk write over many nodes. `batch.positions` is three floats per object, seeded
from where they are now; `batch.flush()` sends the lot in one crossing and answers with how many
landed. With `{ trs: true }` the stride is ten — position, an xyzw quaternion, then scale.

A member that has left the scene is skipped rather than throwing, because a crowd where one agent was
removed this frame is ordinary.

Do not reach for this to move a dozen things: five hundred ordinary position writes are three per cent
of a frame, and the trigger for this is about two thousand nodes a frame.

## three.moveAndSlideAll(positions, motions, options) / three.moveBuffer(n) / three.moveResult

`three.moveAndSlide` for a whole crowd, in one call — the same controller and the same sweeps. It
exists for the shape of the answer rather than for the crossing: over a scene of a few boxes the single
form measures 8.32 µs per agent and this one 1.43 µs, so two hundred agents cost 0.29 ms of a fixed
step instead of 1.66 ms. What went away is a JavaScript result object per agent.

Both are the call's own overhead and neither is what a level costs — "What one call costs, on a
terrain" above has the numbers for one, where the single form is 1.24 ms. The saving here is flat, so
it matters most where the sweeps themselves are cheap.

- `positions` is the capsule centre, three floats per agent, read and written in place — it is your
  position column, so there is nothing to copy back.
- `motions` is the whole step's motion, three floats per agent, read.

Options are `{ radius, height, step, slope, skin, snap, ignore, self, results }` — the same six numbers
the single form takes, one set for the whole crowd, because a crowd is one agent size.

- `self` is how an agent stops colliding with its own mesh, and it is a column rather than one object:
  two ints per agent, that agent's node and generation, whose whole subtree it passes through.
  `three.batch(objects).handles` is already exactly that array; an array of objects also works.
- `ignore` is still the shared set — the lift everybody rides — and takes at most seven alongside a
  `self` column, because the eighth slot is the agent itself.
- `results` is optional and is a `three.moveBuffer(n)`: eight floats per agent, laid out by
  `three.moveResult` — `remaining` at 0, `normal` at 3, `slope` at 6, and a flags float at 7 holding
  `moveResult.GROUNDED | STEPPED | TOUCHED`. Leave it out and only the positions are written.

Everyone moves at once: every agent is swept against the world as it was when the call started, so
agent 3 does not see agent 2's new position. Resolving in array order instead would make the answer
depend on how you happened to store your crowd, and `three.steer`'s separation already assumes
simultaneity. Two agents can therefore end a step overlapping; separation keeps that rare and the next
step's depenetration resolves it.

There is no `floor` in the block: its eight floats are spent and a ninth would cost the stride its
shift. A crowd draws its feet at the capsule bottom, which is centimetres off on a slope and invisible
at crowd distance; the hero who needs better calls `three.moveAndSlide`.

It answers with no node handles. The single form reports `ground` and `hit`; a flat float array cannot,
and "what am I standing on" is a moving-platform question belonging to the one character riding the
platform — that character calls `three.moveAndSlide`.

## scene.pick(x, y)

What is under a pixel of the rendered image, counted from its top-left corner. Answers with an
intersection or null. Needs a GPU device.

## scene.raycast(origin, direction)

What a world-space ray hits. Either vector may be a Vector3, an `{x, y, z}` or an `[x, y, z]`, and the
direction need not be normalised. Answers with an intersection or null.

# Navigation

## scene.nav.load(asset, profile?)

Replace this scene's navigation grid with a profile embedded in an Asset's glTF. The optional
`CUSTOM_physics_navigation` root extension carries named version-1 profiles and a uint32 cell accessor.
It belongs in `extensionsUsed`, not `extensionsRequired`, so assets without it remain ordinary glTF.

Omit `profile` to prefer one named `default`, falling back to the first. A requested name that does not
exist throws. An asset with no embedded navigation, or a profile whose payload cannot be loaded, answers
null. Success answers the same object as `stats()`.

Loading and baking are separate explicit operations. `load` does no voxelization and retains the authored
`sourceHash` for stale-data checks; `bake` builds from the scene's current collision geometry. Either
replaces the previous grid and its fields. `three.nav.load` operates on the rendered scene.

## three.nav.bake(options)

Voxelize the scene's standing room, so `three.nav.path` and `three.nav.field` have a graph to work
over. `{ cell, radius, height, stepHeight, slope, bounds }` — every one a property of the agent except the
last. `step` is an alias for `stepHeight`; when neither is present it defaults to `cell`.

Call it after the level is built. Nothing bakes or loads on demand, because that would hide a cost and
silently rebuild on the first call after anything moved.

`cell` controls voxel resolution and cost. `stepHeight` independently controls the largest rise between
neighbouring horizontal columns, and may span several vertical cells. Match it to the character
controller's step without making the whole grid finer. Diagonal links are conservative: both orthogonal
sides must offer a walkable passage within the step height, so touching obstacle corners are not linked.

Answers with the same object `stats()` does, or null when the region held no standing room, which is an
answer and not an error. A second bake replaces the first.

The bake belongs to its scene — `scene.nav` is the one that does, `three.nav` is whichever scene is
being rendered — so it survives a switch, and the next level can be baked before it is shown.

Check `components` on what comes back: anything above 1 is a level cut into islands, and every other
number will look healthy while half your agents stand still.

## three.nav.stats()

What the current loaded or baked grid contains: `{ cell, radius, height, stepHeight, slope, voxels, solid,
floor, walkable, components, largest, bakeMs, bounds, profile?, sourceHash? }`, or null if there is no grid.
`profile` and `sourceHash` are present for embedded data and absent for a live bake. A loaded profile has
`bakeMs: 0` and reports the counts recorded when the asset was authored.

`bakeMs` and `voxels` decide whether baking is a level-boundary operation or a loading screen for your
level rather than for a reference one.

`components` is the one to check, and it is not a cost: it is how many disjoint regions the standing
room came out in, with `largest` the size of the biggest. Every other number here is a total, and a
total cannot tell a level an agent can cross from the same level in pieces — a doorway one cell too
narrow, a step one cell too high or a ramp that does not quite reach all leave `walkable` looking right,
`field()` returning a live field rather than null, and `direction()` answering `(0, 0, 0)` for every
agent on the wrong side of the break. Above 1 means "there is no path" is the honest answer for some
pairs of points, and the usual cause is a `cell` too coarse for the geometry.

## three.nav.path(from, to, options)

One agent, one route: an Array of Vector3 waypoints on the walking surface, starting at the point given,
or empty when there is no route. `{ limit }` caps the waypoint count.

The straight lines between them have been checked with a capsule sweep at the agent's own size, so a
corner it cannot physically round has not been cut and the path does not look like it is walking cell
centres. The capsule stands on `stepHeight`, since anything lower is walked over. Shortcuts are found on
the grid first and only the ones kept are swept, so the triangles are read once per corner.

The search is A* aimed at the start, so it costs the cells between the two ends rather than the whole
bake: a route across a town square is well under a millisecond, cheap enough to plan every frame under
the cursor. When there is no route it searches the goal's whole region before saying so. A group sent to
one place wants `three.nav.paths`; a crowd steering there continuously wants `three.nav.field`.

**Set `blocks = false` on characters.** The sweep that pulls the route tight meets every mesh that blocks,
including ones added after the bake — so a character standing on a route cuts it, and a character asking
for a path from where it stands gets an empty one, because its first step starts inside itself.
`blocks = false` leaves it clickable and raycastable and takes it out of every sweep.

## three.nav.paths(starts, to, options)

One route per start, all to one goal, from one search: an Array with one entry per start, in order, each
what `three.nav.path` would answer for it alone. `{ limit }` caps each route's waypoint count.

What an RTS does with a selection sent across the map. The search from the goal runs until every start is
settled, and each unit walks and shortens its own route out of the same answer, so twenty units cost about
one search and twenty shortenings rather than twenty searches. On a town bake, twenty units sent 60 m
take about 1 ms in an optimised build.

```js
const routes = three.nav.paths(units.map(u => u.position), target);
routes.forEach((route, i) => units[i].follow(route));
```

Units given separate formation spots are separate goals, so `path` each, or `paths` to the formation's
centre and offset the last waypoint.

## three.nav.field(goals)

Solve towards one or more goals and keep the answer — the verb a crowd uses.

Takes a point or an array of points. Many goals is not several routes: it is one field whose value is
the distance to the nearest of them, which is what a crowd heading for whichever exit is closest wants.

Returns a NavField with `direction(point)` — a unit XZ vector, or zero for nowhere to go —
`cost(point)`, which is Infinity for unreachable, `reaches(point)` and `dispose()`.

Returns null when no goal landed on a walkable cell, which is the usual way a goal is wrong: given at
the height of the floor's underside, inside a wall, or outside the baked region.

Feed the field to `three.steer` rather than calling `direction()` in a loop.

## three.steer(positions, velocities, options)

Seek, arrive and separation over a whole crowd in one crossing. `positions` and `velocities` are
Float32Arrays of three floats per agent — the first read, the second written.

Options are `{ field, goal, maxSpeed, arrive, separation, separationWeight }`. A field wins over a goal,
because a field already knows the way round a wall. `arrive` is how far out an agent starts slowing, and
0 never slows — which is how a crowd ends up orbiting a door.

What comes back is a desired velocity: integrate it yourself, and feed it to `three.moveAndSlide` for
agents that collide or add it straight on for agents that do not.

# Math

## three.catmullRom(points, options)

A smooth curve through sparse control points, as a dense polyline — the path half of the curve pair
(RibbonGeometry is the mesh half).

Pass `[[x, z], ...]` or `{x, z}` control points and get back `[[x, z], ...]` with `samples` points per
control segment (default 16). Type is `'centripetal'` (default), `'chordal'` or `'uniform'`;
centripetal passes through every point without swinging wide of a tight one, which is what a
hand-written road path is. The first and last control points are reproduced exactly.

Feed the result to `field.carve` / `field.stroke` / a scatter avoid corridor so a sparse polyline stops
being a black-and-white zigzag, or pass the raw control points to a RibbonGeometry, which curves them
itself.

## three.clamp(v, min, max) / clamp01(v) / lerp(x, y, t) / inverseLerp(x, y, v) / mapLinear(x, a1, a2, b1, b2)

The scalar block, with Three.js's MathUtils names and Three.js's argument order.

`clamp01` is GLSL's saturate and has no Three.js equivalent. `inverseLerp` answers 0 when `x` and `y`
are equal, because the honest alternative is a division by zero that reads as the whole gradient
disappearing.

These stay in JavaScript on purpose: a host call that allocates in order to answer arithmetic measures
185 ns against the 70 ns of the JavaScript it replaced.

## three.smoothstep(x, min, max) / smootherstep(x, min, max) / band(x, lo, hi)

The 0..1 ramp with flat ends — and the argument order is Three.js's, not GLSL's. GLSL is
`smoothstep(edge0, edge1, x)`; this is `smoothstep(x, min, max)`, value first. Every shader body in this
project uses the GLSL order and every script uses this one, so the two sit a few lines apart in the same
file and swapping them is silent: the answer is still a number in 0..1, just the wrong one.

`smootherstep` has a zero second derivative at both ends (Perlin's), and is what to use when a smoothstep
ramp still shows a crease where it meets the flat part.

`band` is a smooth bump — 0 outside `lo..hi`, 1 in the middle — with no Three.js equivalent. It is the
splat-mask verb, and the reason a layered terrain reads as bands of material rather than one gradient.

## three.pingpong(x, length) / euclideanModulo(n, m) / degToRad(d) / radToDeg(r)

All Three.js MathUtils names.

`euclideanModulo` answers with the sign of the divisor, so `-1 % 4` is 3 rather than -1 — which is what a
wrap-around index or a tiling coordinate wants, because JavaScript's `%` is a remainder and the negative
half of every tiled texture is where that shows. `pingpong` ramps up to `length` and back down forever.

## three.moveTowards(current, target, maxDelta) / moveTowardsAngle(current, target, maxDelta)

Step towards a target at a fixed rate, stopping exactly on it — the linear sibling of `three.damp`.

`damp` closes a fraction of the gap per second, so it is fastest at the start and never quite arrives,
which is right for a camera easing onto a target. This closes `maxDelta` per call and lands exactly, which
is what a turn-rate limit, a reload timer, a fuel gauge and an ammo counter want: anything whose speed is a
rule rather than a feel.

`maxDelta` is a distance, so it is `rate * dt`. `moveTowardsAngle` is the same, taking the short way round
a circle.

## three.wrapAngle(radians) / angleDelta(from, to)

The seam at ±pi, named.

`wrapAngle` folds an angle into `[-pi, pi)` — half open at the top, so exactly pi comes back as -pi, which
is the same heading.

`angleDelta(from, to)` is the short way between two headings, signed. A heading of +3.1 against a target of
-3.1 is 0.08 radians apart this way and 6.2 the straight way, and a character told to turn 6.2 radians
spins a full circle to arrive somewhere it was already almost pointing.

`three.dampAngle` and `three.moveTowardsAngle` are both written in terms of `angleDelta`, so there is one
spelling of the wrap rather than three.

## three.mixColor(a, b, t) / tintColor(colour, k)

Colour arithmetic over whatever `mesh.color` takes — a hex like `0xff8800`, an `[r, g, b]`, an
`[r, g, b, a]` or an `{r, g, b}` — answering with four components, so the result feeds straight back into
`mesh.color`, a uniform, or another one of these.

`t` is not clamped, for the same reason `lerp` does not clamp. `tintColor` scales brightness and leaves
alpha alone, because a tint that also faded the thing out would be a surprise.

## three.seed(n) / randFloat(low, high) / randInt(low, high) / randFloatSpread(range)

Randomness that can be replayed. These keep Three.js's names and do not call `Math.random`: they draw from
a seeded stream `three.seed(n)` resets.

That is a deliberate divergence. `Math.random` throws away the determinism the rest of the engine goes to
some trouble to have — the fixed step, the solver's own accumulator and `state_hash` all exist so that the
same inputs produce the same frame, and one `Math.random()` in the gameplay layer costs all of it: a bug
that reproduces on the tester's machine and not on yours, with no way to bisect. A script that wants an
unrepeatable number still has `Math.random`.

`randInt` is inclusive at both ends, as Three.js's is. `new three.Random(seed)` is the same generator owned
by the caller, for when two systems must not perturb each other's sequence.

## three.hash(x, y, seed) / noise2(x, y, options) / fbm2(x, y, options)

Noise, sampled at a point rather than baked into a grid — which is the shape that composes: the same call
fills a texture in a double loop, feeds `field.fill((x, z) => ...)` for terrain, and answers a single spawn
test.

- `hash` is three ints in and a number in 0..1 out, and the same three always answer the same.
- `noise2` is smooth value noise on a unit lattice, one feature per unit of x and y, taking
  `{ seed, period }`.
- `fbm2` is `octaves` layers of it, each twice as fine and half as strong, normalized back to 0..1 — the
  verb behind every generated rock face, bark, dirt and cloud in `examples/` — taking
  `{ octaves, seed, period, lacunarity, gain }`.

`period` is what makes it tile: pass the number of cells across the image and the left edge meets the right.
`fbm2` tiles correctly only because each octave's period is scaled with its frequency, which is the part
that is wrong when it is written out by hand — and the reason a hand-rolled tiling fbm shows a seam at
exactly one octave's worth of the image.

## three.damp(current, target, lambda, dt)

Move `current` towards `target` by a fixed fraction of the remaining distance per second.

`lambda` is the rate — 1 is lazy, 5 is a normal follow, 20 is nearly rigid — and `dt` is in seconds:
`three.clock.dt` as it comes. Three.js spells this `MathUtils.damp`.

`three.dampAngle` is the same taking the short way round a circle, which is what a heading needs and what
the plain one gets wrong at exactly the place a mouse look crosses constantly.

## three.smoothDamp(current, target, state, smoothTime, dt, maxSpeed)

A critically damped spring — the one to reach for when `damp` overshoots the feel you wanted. The difference
is momentum: `damp` is fastest at the start and asymptotically slow at the end, right for a camera easing
onto a target and wrong for anything that should look accelerated.

`state` is an object this writes `.velocity` into, and it must outlive the frame. One created inside the
loop is a spring re-launched from rest sixty times a second, which looks exactly like `damp` with a worse
constant and is the one way to use this and see nothing.

`smoothTime` is roughly how long the move takes, in seconds.

## new three.CatmullRomCurve3(points, closed, curveType, tension)

The three-dimensional half of the curve pair, and the one a loop samples rather than a bake consumes: a
camera rail, a patrol route, a rope. Three.js's class and method names — `getPoint(t)`, `getPointAt(u)`,
`getTangent(t)`, `getLength()`, `getPoints(n)`, `getSpacedPoints(n)`.

`getPoint` and `getPointAt` are not the same function, and the gap between them is what makes hand-written
rail code look wrong. `t` is the curve's own parameter, spread evenly over the control segments, so an
object moving at a constant `t` per second speeds up through the widely spaced ones and crawls through the
close ones. `u` is spread evenly over the length, and that is the one anything moving wants.

`three.catmullRom` is the other half: a ground path, `[x, z]` in and a dense polyline out, for
`field.carve`, `field.stroke` and RibbonGeometry.

## three.scatter(options)

Where to put a hundred trees: `{ count, seed, onTerrain, bounds, spacing, minHeight, maxHeight, maxSlope,
avoid, accept }`.

Returns `[{ x, y, z, normal, index }]` — placements, not meshes, because the loop that turns a placement
into a mesh is three lines and the caller almost always wants to vary the colour or the scale per point.

- `onTerrain` is a TerrainGeometry or a Field and supplies the height and the normal; `bounds` defaults to
  that terrain's own extent.
- `avoid` takes `{ x, z, radius }` circles and `{ path, width }` corridors, so the same polyline that carved
  the river keeps the trees out of it.
- `maxSlope` is in degrees off flat.
- `accept` is `(x, y, z, normal)` — four arguments, **not** the record the list comes back as. It is the
  last test run, after the cheap ones have rejected most candidates, and returning false drops the point.
  `normal` is `[x, y, z]`.
- `spacing` is a minimum separation enforced by rejection, not a guarantee: the sampler gives up after a
  bounded number of tries and returns a shorter list rather than spinning, so read `.length`.

The same seed places the same points, which is what makes a screenshot comparable to yesterday's.

# Systems, entities and loops

## three.systems.step(name, fn, options) / frame / late / add / remove / enable / list / outline / report / clear / three.systemLoad(budgetMs)

The ordered system registry. `three.setFixedLoop` and `three.setAnimationLoop` each take one callback, so a
game with five things to do a frame has one function with five things in it — and that is what this replaces.

It makes nothing faster and is not meant to: every JavaScript-side data layout measured inside the noise
floor of the measurement itself. What it makes is a frame you can read and a slow one you can attribute.

The verb is the clock:

- `three.systems.step(name, fn)` is the fixed one — zero or more times a frame at `three.clock.fixedRate`,
  the same `dt` every call — and it is where the rules of the game go, because movement and collision drift
  when the step they integrate over does not.
- `three.systems.frame(name, fn)` is once per drawn frame, handed what that frame was actually worth, and it
  is where the camera, the fades and the uniform writes go.
- `three.systems.late(name, fn)` is once per drawn frame too, after every frame system **and after the
  camera `attach()` follows has moved** — for whatever has to agree with the camera this frame draws
  with: an HP bar or a name placed over a character with `three.camera.project`. From a frame system
  such a label trails a moving camera by one frame.
- `add()` is the same thing with `{ phase }` left as an option (`'fixed'`, `'frame'` or `'late'`), for
  when the phase is a variable.

They run in the order you register them. For the one system in a file that has to break that, name the
neighbour: `{ before: 'fire' }` or `{ after: 'Player.pose' }`, one name or a list, and a name registered
further down the file is fine. `{ first: true }` and `{ last: true }` are the two ends of the game's own
list — the engine's systems still bracket them, the rules drain ahead and the entity write-back behind. A
loop is refused where it is made; a name that matches nothing is said once and otherwise ignored. There is
also a numeric `{ order }`, which is what the engine's own systems use, but a game should not need it.

`outline()` prints the tick — `step  spawn → player → foes` on one line, `frame autopilot → fire` on the
next and `late  bars` after that. A line per list because they are separate lists: every step this frame
owes runs before any frame system, and every late system runs after the camera follow that comes after
them all.

Adding a name that exists replaces it, so a re-run top level ends up with one copy of each system rather
than two.

Systems are handed seconds, unlike the animation callback, which keeps Three.js's milliseconds because it
keeps Three.js's name. `three.setAnimationLoop` and `three.setFixedLoop` are themselves systems now, under
the reserved names `animation` and `fixed`, which is why a script that has never heard of this is unaffected
and why a later `setAnimationLoop` cannot silently evict the whole list.

A system that throws does not stop the others — that is most of the point, because with one callback a throw
in the fruit code stops the camera. It is not swallowed either: the message names the system, repeats a few
times and then goes quiet, and `report()` keeps counting. Nothing is disabled behind your back.

- `list()` answers `[{ name, phase, order, enabled }]` in the order they run, steps first.
- `report()` answers `[{ name, phase, enabled, ms, peak, calls, errors }]` most expensive first, where `ms`
  is a rolling average of milliseconds per frame — so a fixed system that ran four times reports what all
  four cost — and `peak` is the worst frame since it started, because a mean of 0.4 ms hides a system that
  spends 9 ms once a second and that is the one a player feels.
- `three.systems.frameMs` is the total and `three.systemLoad(budgetMs)` is it as a 0..1 fraction.

Timing costs two `three.clock.wall` calls per system per call, about 3 µs a frame for ten systems;
`three.systems.profile = false` turns it off. `clear()` forgets everything, and `new three.Scene()`
deliberately does not — a Scene is the contents of the world and these are the rules it runs under.

## three.cooldown(duration, options)

A scalar timer for the `if (x > 0) x -= dt` pattern — a spin window, a hurt window, coyote time.

It is ticked by a lazily-registered `three.systems` entry rather than read off `three.clock.time`, because
the game clock advances once per host tick and a window shorter than one fixed step would see no time pass
across a multi-step catch-up frame. A paused clock still freezes it either way.

See the Cooldown class for `start`, `cancel`, `active`, `ready`, `recovering`, `remaining`, `progress` and
`elapsed`.

## three.cutscene.load(path, options) / create(spec, options)

A timeline of actor strips, camera keys and named events — a cutscene — played on the game clock. Cutscenes
are authored in Blender: `load` reads the `.cutscene.glb` (or `.gltf` + `.bin`) the Blender exporter writes, and
refuses any other file. `create` builds one from a spec in code. Both answer a Cutscene.

```js
const hero = three.load('characters/hero.glb').instantiate('hero', { materials: true });
scene.add(hero);
const cs = three.cutscene.load('cutscenes/intro.cutscene.glb', { actors: { hero } });
cs.on('say', e => ui.say(e.text)).on('end', () => G.mode = 'playing');
cs.play();
```

**The file** is a mesh-less glTF whose `CUSTOM_cutscene` root extension holds the timeline; see
`extensions/cutscene.md` in the Blender add-on for the format. `load` reads versions 1 and 2 of it; version
2 is version 1 plus an actor's `place` and the `turn` strip, below. `load` refuses a file without the
extension, of any other version, with a `place` or a `turn` while it says version 1, or whose strips name a
path, animation or actor it does not have.

**The spec** is what `create` takes and what `load` produces from the file — `cs.spec` on a loaded cutscene
is it, with each move's `path` index replaced by that path's points and `file` naming the glTF:

```js
three.cutscene.create({
  actors: [ { row: 'hero', strips: [
    { type: 'move', start: 0, end: 3, clip: 'walk', path: [[0,0,0],[2,0,1],[5,0,1]], ease: 'inout' },
    { type: 'play', start: 3, end: 3.5, clip: 'wave', loop: false, fade: 0.2 } ] } ],
  camera: [ { at: 0, eye: [8,3,8], target: [2,1,0], fov: 50, cut: true },
            { at: 3, eye: [4,1.6,3], target: [5,1.4,1], fov: 35, ease: 'linear' } ],
  events: [ { at: 0, name: 'music', data: { track: 'tense' }, always: true },
            { at: 3.2, name: 'say', data: { text: 'Not today.' } } ],
  duration: 8,
}, { actors: { hero } });
```

- An actor's `row` is found in `options.actors` (an object or Map of id to object), then
  `options.level.objects`, then `options.scene.getObjectByName`.
- An actor's `place: { position: [x, y, z], rotation: [x, y, z, w] }` is where it stands when the cutscene
  starts, in place of the object's own position and rotation (its scale is kept). It is read when the
  cutscene is built, and the object goes there on the first `seek` or `play`.
- A `move` walks its path at even speed over `[start, end]`, eased (`linear`, `in`, `out`, `inout`), facing
  along it unless `turn: false`, and loops its `clip` while it walks. Path points are in the actor's parent
  space. After the move the actor stays where it ended.
- A `turn` (`start`, `end`, `ease`, and one of `point: [x, y, z]` or `actor: '<row>'`) turns the actor about
  +Y, the short way round, to face the point, or the other actor where that one stands as the turn begins. It
  plays no clip, so whatever plays carries on. A target straight above or below leaves the heading as it
  was.
- The heading at any time comes from the latest `turn` or turning `move` begun, the later in the list on a
  tie; a turn starts from the heading the strips before it give, and before any of them the actor keeps its
  home rotation. Every frame is worked out from its time alone, so a sought frame and a played one match.
- A `play` starts its `clip` at `start`, crossfading over `fade` seconds. With an `end` it stops there and
  holds the pose it ended on, which is what Blender shows; without one it runs until the next strip.
  `loop: false` holds the clip's last frame.
- Any strip may carry `speed` (1) and `offset`, the clip time in seconds it starts at (0).
- Camera keys ease from one to the next; `cut: true` jumps at the key instead, and `ease: "linear"` (or `in`,
  `out`) changes how the camera arrives at that key from the one before.
- Events fire once when the playhead crosses them, handed their `data` plus `name` and `at`. An `end`
  event sets the length; without one it is `duration`, or the last thing on the timeline.

A strip with `animation: i` plays a **one-off clip**: acting stored in the cutscene file itself, as its
glTF animation `i`, rather than in the character's own `.glb`, so a spec with one needs the `file` it is in
and the actor's stub `node` there — which `load` always fills in. When the cutscene is built, each one is
bound to its actor by name — the file's stub node for the actor to the actor's object, its bone stubs to the
nodes of the same names under it — and added to the actor's asset under the strip's `clip` name (suffixed
`#2`, `#3` … if the asset already has a clip by that name), so `object.animations` lists it and `play`
finds it. `dispose()` takes it off again. Such an actor has to be the root of an `asset.instantiate()` or
`asset.node()` tree; baked and `skeleton: true` characters both play one, a baked character composing it on
the CPU because its pose table has no frames of it. A bone the file names and the actor does not have
refuses the whole cutscene, naming the bone.

Options: `level`, `actors`, `scene`, `camera` (false leaves the camera alone) and `restoreCamera` (false
keeps the last shot after the end).

## three.Entity

The base class, and the shortest way to an entity: `class Critter extends three.Entity`, with no
registration call beside it.

The class registers itself on first use — a spawn, a rule, an `of()` — reading its own statics: `capacity`,
`columns`, `parent`, `body`, `volume`, `trigger`, `collides`, and `name` (the class name unless a static
`name` overrides it).

`super()` first in the constructor, and it is not a formality: that is where a bare `new Critter()` is
refused, which is the one check a class with no columns cannot get any other way. An untracked instance has
no node in the scene, no body in the solver and no place in the live list, and the first sign of it is a
thing that never appears.

Everything `three.track` installs is inherited: `spawn`, `of`, `remove`, `column`, `all`, `count`, `free`,
`compact`, `clear`, `dispose`, `on`, `off`, `system`, `pose`, `flush`, `sync`, `handles`, `transform`, and
iteration.

There is no `update()` to override, on purpose: continuous work is a system with a readable `{ order }`, and
a per-entity update method is the ninety-line animation callback again, once per class.

## three.track(Class, options)

The same registration as `three.Entity`, for a class that already has a parent and cannot extend it — the
options are the argument here and the statics there, and nothing else differs.

It answers with a Proxy that refuses a bare `new Class()`; capturing it is optional, because every static is
installed on the class itself.

It owns the object → instance map, the spawn ritual, the body, the volume, the live list and a compaction
registered as `<Class>.compact` — so `Class.of(hit.object)` is the instance and `c.remove()` is the whole
removal.

Options are `{ parent, columns, capacity, body, volume, trigger, collides, name }`:

- `columns` is `{ position: 3, motion: 3 }` and needs a `capacity`, because a column cannot grow without
  dangling every live window into it.
- `body` is what `three.physics.add` takes, or a function of the instance answering one.
- `volume` is `{ shape: 'capsule' | 'sphere' | 'box', radius, height | size, offset }` for an invisible
  kinematic body beside the drawn node, carried by `<Class>.follow`; `trigger` is the same with
  `trigger: true`.
- `collides` is written to every mesh in `this.object`'s subtree.
- `parent` hangs the nodes off a Group. It is refused alongside a `body` — a body-backed node has to be a
  direct child of the scene — but allowed alongside a `volume`, which is its own node and reads a world
  position to follow.

The constructor sets `this.object` to the Mesh or Group, and may write `this.position[0]` on line one: the
column slot exists before it runs.

`Class.spawn(...args)` is the only way in. `new Class()` throws, because an untracked instance has no slot,
no body and no place in the live list and every one of those failures is silent.

Statics: `spawn`, `of`, `remove`, `column(field)`, `all()`, `count`, `free`, `capacity`, `compact()`,
`clear()`, `dispose()`, `on()`, `off()`, and iteration — `for (const c of Critter)`. Instance hooks:
`onSpawn()` and `onRemove()`. There is no `update()` to override, for the reason given under `three.Entity`.

## three.instanceOf(object)

Which tracked instance owns this object — a drawn node, one of its child meshes, or a volume — or null.

It walks up the parent chain, because a raycast and a query answer with the leaf that was hit and an
assembled character is a Group of eleven meshes. The global reverse of `Class.of(object)`, and what a rule
keyed on "what are these two things" opens with.

## Decorators: `@three.systems.step`, `@three.entity`, `@three.key`, `@three.owned`

Game classes can say what their methods are for where the methods are written. These are standard (TC39)
decorators:

```js
@three.entity({ capacity: 64, parent: groups.pack })
class Critter extends three.Entity {
    @three.owned bite = three.cooldown(0.6);

    @three.systems.step({ when: () => G.mode === 'playing' })
    walk(dt) { … }                        // each live critter, every fixed step

    @three.systems.frame
    static flow(dt) { … }                 // once a frame, for the whole pack

    @three.key('space', 'pounce')
    static pounce() { … }
}
```

`@three.systems.step`, `@three.systems.frame` and `@three.systems.late` make a method a system, named
`<Class>.<method>` in `three.systems.report()`. They take `three.systems.add`'s options, plus `when`: a
function answering whether the system runs this tick, which replaces a mode check at the top of the method.

- On a `three.Entity` class, a static method runs once per tick and an instance method runs on every live
  entity. They register with the class, so `Critter.dispose()` removes them. A class's static systems run
  before its per-entity ones unless `after`/`before` say otherwise.
- On any other class, a static method registers when the class is defined, and an instance method when an
  instance is made. The latest instance owns the name, so a rerun replaces the system rather than adding one.

Called with a name, the same three are the ordinary registry verbs — `three.systems.frame('fade', fn)`.

## three.entity(options)

`@three.entity({ capacity, columns, parent, body, volume, trigger, collides, name })` on a class that
extends `three.Entity`: the statics written as one object, and the class registered as soon as it is
defined rather than on its first spawn — so its decorated systems run from the start. A static field in the
class body wins over the same option.

## three.key(name, description, options)

`@three.key('space', 'jump')` binds a method to a key, as `three.onKeyDown` would; `{ up: true }` binds the
release instead. A static method is bound when the class is defined, an instance method when an instance is
made, and the latest binding owns the key. The description defaults to the method's name.

## three.keys()

Every key a `@three.key` bound, and what it does: `{ space: 'jump', p: 'pause' }`. What a help line or
`three.debug.write({ keys: three.keys() })` wants, so the list of keys is written once, on the methods.

## three.owned

`@three.owned field = value` on an entity's field: when the entity is removed, the field's value is
disposed (`value.dispose()`). For a cooldown, a texture or a material an entity made, which would otherwise
outlive it — `three.cooldown` in particular stays registered until it is disposed.

## three.emit(a, verb, b)

The game raising its own event: `three.emit(player, 'use', door)` reaches `Door.on('use', Player, fn)`
exactly as a trigger reaches an `'enter'` rule, so a rule cannot tell whether a solver or a keypress raised
it. Either argument may be an instance or an Object3D.

It dispatches at once, where an engine event is queued and delivered by the `rules` system — a handler that
deletes a body from inside the solver is a hazard the game cannot see, and the game knows when it is safe
where the solver does not.

Answers with how many rules fired.

## three.rules()

Every registered rule: `{ name, event, subject, matcher, order, enabled, failures }`.

The pair-dispatch half of `three.systems.report()`, and how you find the rule that is throwing sixty times a
second after its message has stopped repeating in the log.

## three.setAnimationLoop(fn)

Run `fn(elapsedMs)` once per frame, or null to stop. Synchronous only. The next `run_script` reports how many
frames it ran, whether it is still running, and why it stopped if it did.

Only one callback exists: registering a second replaces the first.

It survives `new three.Scene()`, and so does the scene it was built for, so a callback holding meshes from an
older scene goes on moving them where nobody can see them — stop it yourself, or re-register it after the
swap. It only throws once that scene is disposed.

The milliseconds are the game clock (`three.clock.time * 1000`), so they stop when `three.clock.timeScale` is
0 and start at 0 on the first frame rather than carrying the boot.

## three.setFixedLoop(fn)

Run `fn(dt)` at a fixed rate — zero or more times per frame, as many as the clock owes at
`three.clock.fixedRate` (60 Hz by default), capped at eight.

`dt` is the same number every call, in seconds, which is what makes gameplay written against it produce the
same result on a slow machine as on a fast one. This is where movement, timers and rules belong;
`setAnimationLoop` is where drawing the consequence belongs.

The accumulator is the host's, not yours: one written in the animation callback spends the script budget
catching up and gets the callback stopped instead of stuttering.

Runs after the frame's physics and before the animation callback. Same rules as `setAnimationLoop` —
synchronous, one of them, null stops it.

## three.frame

How the frames have gone, and where the last one went: `{ running, ticks, overruns, droppedSteps, ms }`.

`overruns` is how many frames spent more than 8 ms in JavaScript — half a 60 Hz frame, the point at which the
script has stopped leaving room for the draw it sets up. Nothing is logged when it happens, so this is the
number to read if you suspect hitching. Under `--mcp` alone it stays 0, because there an overrun stops the
callback instead of counting it.

`droppedSteps` is fixed steps the clock owed and gave up on, since the process started. A frame whose fixed
steps together cost more wall time than the game time they were catching up takes one step and drops the
rest, so the game falls behind honestly instead of owing eight more of them to the next frame — the
difference between a stutter and a ten-second freeze. The engine says so once and counts the rest here; a
number that keeps climbing while you play is a fixed system too slow for the rate it asked for.

`ms` is the last finished frame — read it from inside a system and it describes the frame
before, which is complete. `{ handlers, fixed, frame, jobs }` are the four spans that add up to `total` and
are what the 8 ms is measured against:

- `handlers` — key, click and physics-trigger handlers.
- `fixed` — every fixed step this frame owed, together.
- `frame` — the animation callback and the frame-phase systems.
- `jobs` — one queued mesh upload and the microtasks it settled.

`solver` is outside `total`, because it is outside the budget: the physics step runs above the script's window
and is the host's own work, so a callback is never stopped or counted for it. It is reported because a frame
that spends 10 ms in the solver and 3 ms in script is a frame whose script is not the problem.

`host` is residual wall time across the engine's tick-and-render boundary: scene preparation and bounds,
draw-list and shadow fitting, uploads and command recording, after subtracting the measured script and solver
spans and the waits instrumented around steady-state Vulkan fences, swapchain acquire/present and headless
completion/readback. It is not the whole host thread: event polling and MCP request handling happen before
this boundary. Resize and swapchain-rebuild work is inside it, including any device-idle wait that exceptional
path needs. A `--screenshot` frame also includes PNG encoding and file I/O after its readback wait.

It is therefore neither `total` nor “wall minus GPU”: GPU timestamps are a separate clock and are never
subtracted to manufacture a CPU number. Windowed and fixed-count headless renders publish it only after the
draw completes, so a callback consistently sees the previous completed frame. A server running headless
without drawing reports the residual work around its tick alone.

`three.systems.report()` is the rolling per-system version and the one to reach for next: this splits a frame
into four spans, that splits two of those spans by name.

# The headset

A headset draws both eyes in one pass where the device can: every draw reaches both eyes, each into a layer of
its own, and the tonemap puts the two side by side. Geometry, the depth prepass and the ambient occlusion
depth are recorded once for both. A script sees nothing of it except in `three.stats()`, where the prepass
counts in `sceneMs`.

Text and menus go on a `three.UiPanel`, a quad in the scene with the interface drawn on it, which the right
hand's laser presses with `panel.pointer(three.xr.right)`. `three.ui` and `three.debug.overlay` are drawn over
the finished frame, the same in both eyes, and are for a desk.

A post pass runs once per eye, and each eye is a frame of its own: `p.uv` runs 0..1 across one eye and
`p.resolution` is one eye's, a blur's neighbours stop at the eye's edge instead of reaching into the other
eye, and a pass image keeps one copy per eye, so a history is each eye's own. A pass costs two draws (or
two dispatches) of half the pixels each.

## three.xr.refreshRate

The headset display's rate in Hz, and `0` off a headset. Setting it asks for the rate in `three.xr.refreshRates`
nearest to the one given; the display switches a few frames later, so reading it straight back still gives the
old rate. `0` hands the choice back to the runtime.

A lower rate is more time for every frame: 120 Hz leaves 8.3 ms, 90 Hz 11.1 ms and 72 Hz 13.9 ms. A scene that
cannot keep up at one rate is smoother at a lower one it can hold than at a higher one it drops frames at.

Like the depth prepass it belongs to the renderer: `new three.Scene()` does not reset it. On Quest the
`debug.oculus.refreshRate` system property overrides any request until it is cleared with
`adb shell setprop debug.oculus.refreshRate ""` or the headset restarts.

```js
three.xr.refreshRate = 90;
```

## three.xr.refreshRates

The display rates the headset offers, lowest first on Quest 3 — `[72, 80, 90, 120]` — and `[]` off a headset.
Filled once the session is focused, so a script that reads it at boot sees `[]` on the headset too.

## three.xr.foveation

How coarsely the edge of each eye's view is shaded: `'off'`, `'low'`, `'medium'` or `'high'`. `'medium'` by
default on a headset that can, and always `'off'` off one.

The scene and the depth prepass shade the middle of each eye's view at full resolution and the rest in 2x2 or
4x4 blocks of pixels, centred on each lens. The lens blurs the edge of the view anyway, and the edge is most of
the pixels, so this is the largest saving there is for a scene whose cost is in its fragments. `'low'` keeps
more of the view sharp, `'high'` less. The post chain and the interface are never foveated.

Like the refresh rate it belongs to the renderer: `new three.Scene()` does not reset it.

```js
three.xr.foveation = 'high';
```

## three.xr.renderScale

Fraction of the XR runtime's recommended eye resolution (`0.4` to `1.5`). Applied between frames by idling the GPU, rebuilding the OpenXR eye swapchain, and resizing the target's MSAA, depth, and foveation images.

```js
three.xr.renderScale = 0.85;
```

## three.xr.eyeSize

Read-only `{ width, height }` of one rendered eye in pixels. `{ width: 0, height: 0 }` off a headset.

## three.xr.presenting

Whether frames are going to a headset right now. False at a desk, and on the headset until the session is
running, so a script that boots there reads `false`; the first animation frame reads `true`.

## three.xr.passthrough

The room, in colour, behind the scene instead of its background. While it shows, the background colour and any
sky are not drawn and the scene's alpha decides where the room shows through: an opaque mesh covers it, a
`transparent` one covers it by its opacity, and `AdditiveBlending` light brightens the room without covering
it. `scene.background` keeps its value and comes back when passthrough is turned off.

False off a headset and on one that cannot, though the request is kept. Like the refresh rate it belongs to
the renderer, but a reload turns it off: the room is the game's to ask for.

```js
if (three.xr.passthroughSupported) three.xr.passthrough = true;
```

## three.xr.passthroughSupported

Whether this headset can show the room: true on Quest 3 and 3S, false off a headset. Known at boot.

## three.xr.head

Where the player's head is, in the world: `position` (between the eyes), `direction` (where it looks, a unit
Vector3) and `tracked`. At a desk it is the camera's eye, looking where the camera looks. Read-only: the player
moves with `three.camera`, which is the rig.

`three.camera.position()` is the rig's orbit point and does not follow the head, so this is what to place
things by — a holster at the hip, a menu in front of the eyes. The tracking space's origin is the play area's
centre, not where the player stands, so a game that needs the player at a mark reads the head. While the
headset has lost tracking, `tracked` is false and the head stays where it was last seen.

```js
const h = three.xr.head.position;
basket.position.set(h.x + 0.25, h.y - 0.8, h.z - 0.2);
```

## three.xr.left / three.xr.right

The two hand controllers, each an `XrHand`. Off a headset neither is connected and every value reads as nothing
held, so a game written for the headset still runs at a desk. Everything below is per hand, read each frame.

```js
const r = three.xr.right;
if (r.pressed('trigger')) shoot(r.aim.position, r.aim.direction);
r.grip.add(sword);
```

## three.xr.right.connected

Whether the controller is in hand and tracked. False off a headset, while the system menu is open, and while the
controller has lost tracking. A hand that disconnects lets go of every button, so each held button reports its
`released` edge.

## three.xr.right.trigger / squeeze

How far the trigger and the grip button are pulled, `0` to `1`. As buttons, `'trigger'` and `'squeeze'` count as
held from `0.6` until they fall back to `0.4`, so a finger resting at the threshold does not chatter.

## three.xr.right.thumbstick

`[x, y]`, each `-1` to `1`. **`+y` is the stick pushed forward**, which is OpenXR's sign and the opposite of a
WebXR gamepad's axis.

## three.xr.right.isDown(name) / pressed(name) / released(name)

Whether a button is held, went down this frame, or came up this frame. The names are `'a'` and `'b'` on the right
hand, `'x'`, `'y'` and `'menu'` on the left, and `'stick'` (the thumbstick's click), `'trigger'` and `'squeeze'`
on both. A button the hand does not have reads `false`; a name that is not a button throws, listing the ones
that are. The right hand's menu button is the system's and never reaches a game.

## three.xr.right.vibrate(amplitude, seconds)

Buzz the controller: `amplitude` from `0` to `1` (default `1`), for `seconds` (default `0.1`; `0` is the shortest
pulse the controller makes). Amplitude `0` stops a buzz. Nothing happens off a headset.

## three.xr.right.grip / aim

Groups the engine keeps on the controller every frame, in the world, in the scene being shown. `grip` is where
the hand holds things, and an object added to it is carried; `aim` is where the controller points, along its
`-Z`. Both are hidden while the controller is disconnected.

They cannot be moved, turned or shown by a script: that throws. Move a child instead. Give a controller model
`collides = false`, or a raycast from `aim` hits it first.

A tracked group has no body of its own, so `three.physics` cannot use it. To push or hold things with a hand,
keep a top-level kinematic body on it with `track`, and join what the hand holds to that body:

```js
const palm = new three.Mesh(new three.SphereGeometry(0.03), material);
palm.visible = false;
scene.add(palm);
three.xr.right.track(palm);
three.physics.add(palm, { shape: 'sphere', kinematic: true });
// On a squeeze near something:
three.physics.joint(palm, held, { type: 'fixed' });
```

## three.xr.right.track(object, space) / untrack(object)

Keep a top-level object on the hand's `'grip'` (the default) or `'aim'` from now on, and let it go. The engine
places a tracked object before the physics step, so a kinematic body on it meets the solver where the hand is
this frame. Copying `grip` onto a body in the animation callback reaches the solver a step late, and what the
body holds trails the hand by however far it moved in that step.

- The object has to be added straight to the shown scene, and not be a dynamic body: the solver moves those.
  Anything else throws.
- While it is tracked, writing its position, rotation or scale throws; move a child of it instead.
  `untrack` leaves it where the hand last put it.
- Its visibility stays the script's: unlike `grip` and `aim`, it is not hidden while the controller is away.
  It stays where the hand was last seen.
- Moving it under a parent, or removing it, ends the tracking.

A body on a hand still moves only when the world steps, 60 times a second unless `three.physics.rate` says
otherwise. On a 90 or 120 Hz headset, set the rate to the display's, or what the hand holds moves on every
other frame.

## three.xr.right.aim.direction

The way `aim` points, a unit vector in the world: what `scene.raycast(r.aim.position, r.aim.direction)` takes.

## three.xr.right.grip.velocity / angularVelocity

How fast the grip (or `aim`) moves, a Vector3 in metres a second, and how fast it turns, in radians a second
about the axis it turns around, both in the world's axes. On a headset these are what the runtime measured,
which is smoother than any difference of two poses; a synthetic or emulated hand has them worked out from its
poses, averaged over 50 ms. They are relative to where the player stands, so moving the rig adds nothing.
Zero while the controller is away.

What a thrown object leaves with:

```js
if (r.released('squeeze') && held) {
  three.physics.remove(palm);              // and the joint with it
  const v = r.grip.velocity, w = r.grip.angularVelocity;
  three.physics.setVelocity(held, [v.x, v.y, v.z]);
  three.physics.setAngularVelocity(held, [w.x, w.y, w.z]);
}
```

## three.xr.right.profile

Which controller the hand holds, such as `'oculus/touch_controller'`; `''` when none. `'synthetic'` for a hand a
script is holding, `'emulated'` for the mouse.

## three.xr.right.handedness

`'left'` or `'right'`.

## three.xr.right.press(name, value) / release(name) / tilt(x, y) / place(position, direction) / connect()

Hold a hand from a script, for a test with no controller in it, the way `three.input.press` holds a key. Any of
these connects the hand. `press` takes the pull for `'trigger'` and `'squeeze'` (default `1`); `place` puts both
grip and aim at `position`, pointing along `direction`, relative to where the player stands and faces — as a
real controller reports. They take effect on the next frame.

## three.xr.releaseAll

Lets go of everything `press`, `tilt`, `place` and `connect` held.

## three.xr.emulate

The mouse and keyboard as the two hands, at a desk. The right hand sits on the pointer's ray and points along
it: the left button is its trigger, the right button squeeze, the middle button the stick's click, `1` and `2`
are A and B, and the arrows its stick. The left hand hangs low and to the left of the view: Q and E are its
trigger and squeeze, `3` and `4` X and Y, M menu, WASD its stick.

The keys and buttons it takes are the hands' alone while it is on — `three.input` does not see them — and the
mouse stops turning the camera. It does nothing on a headset, where the controllers are the hands, so a game
can turn it on unconditionally.

```js
three.xr.emulate = true;
```

# The clock

## three.clock.wall

The process's own monotonic clock, in milliseconds, and the one reading on `three.clock` that is not game
time.

Everything else there is scaled by `timeScale` and stops dead when paused, which is what makes
`x += speed * three.clock.dt` need no check — and what makes it useless for the one question a profiler asks,
because a system timed on the game clock reads zero while paused and four times its true cost in slow motion.

So this answers a different question: how long did that take, in real milliseconds, whatever the game clock
is doing. Two readings and a subtraction; a host call answering a number is 143 ns.
`three.systems.report()` is built on it and is usually what to reach for instead.

Its origin is when the JavaScript runtime opened and is shared with nothing else — differences are what it is
for. Read only.

## three.clock.time / three.clock.dt

The game clock, in seconds. `time` is what the frames have added up to and `dt` is what the frame being drawn
is worth — 0 before the first frame and 0 while paused, so `x += speed * three.clock.dt` needs no check for a
pause.

`dt` is clamped: a frame that took longer than 100 ms of wall time reports 100 ms, so a breakpoint or a long
tool call stutters rather than teleporting the world a second forward. Both are read-only.

## three.clock.timeScale / three.clock.paused

Wall time to game time: 1 is real time, 0.25 is slow motion, 3 is fast forward and 0 is paused.

It reaches everything — the clips, the physics, the fixed loop, the follow camera, the argument
`setAnimationLoop` is handed and `p.time` in a post body — because all of them are handed one delta rather
than reading a clock of their own.

Negative throws: nothing downstream of it can run backwards. `paused` is a read-only `timeScale === 0`; pause
by writing 0 and resume by writing the scale you want back.

## three.clock.advance(seconds)

Move the clock by hand, whatever the scale is — which is how a pause is single-stepped:
`three.clock.timeScale = 0` and then `advance(1 / 60)` is exactly one frame of world, clips and bodies and
fixed steps and `p.time` together.

It lands on the next frame rather than immediately, so under `--mcp` the order is `run_script`, a frame,
screenshot. Two runs that ask for the same amount draw the same picture, which is what makes a screenshot with
a post pass reproducible.

Calls accumulate into one frame rather than queueing frames, and that is the one way this verb can lie to you:
ten `advance(1 / 60)` before the next frame boundary is a single frame worth a sixth of a second, and the
solver catches up at most five steps and drops the rest while the fixed loop does the same at eight. Measured:
ten in one call moved the clock the full 0.167 s and dropped a falling body 1.41 units where ten stepped
frames drop it about 2.8. The time lands and the world does not.

To step n frames, call it once per frame boundary — under `--mcp` that is n round trips.

## three.clock.fixedRate / three.clock.fixedDelta

How many fixed steps a second of game time is worth — 60 by default, 1 to 240 — and the step that follows from
it, in seconds.

It does not change the solver's rate, which is `three.physics.rate`: a script asking for 30 Hz gameplay must
not quietly halve the accuracy of every contact in the scene.

# Input

## three.input.isDown(key)

Whether a key is held right now. Poll this in the animation callback for continuous movement — a held key
fires no repeat events.

## three.input.pressed(key) / released(key)

Whether the key went down (or up) during the frame being drawn. Meaningful inside the animation callback;
between frames it reports the last frame, which is almost always nothing.

## three.input.text

What was typed this frame, as UTF-8, with modifier chords, control characters and the function-key range
filtered out. The layout and the shift key are already applied, so this is what a text field wants rather
than the key map.

## three.input.keys()

Every key name there is. The same list the host searches, so it cannot be out of date.

## three.input.clicked

Whether a click finished this frame — `three.input.pointer.clicked` without reading the rest of the mouse. A
click is a press and a release close together in place and in time, so the release of a drag is not one.
`three.onClick(fn)` is the same edge with a handler.

## three.input.consume(key)

`pressed(key)` that answers true once a frame. The fixed loop runs zero to eight steps a frame, so an edge
read with `pressed` inside it is seen by every step or by none; `consume` gives it to the first step that asks
and answers false to the rest.

## three.input.press(key) / release(key)

Hold a key down from a script, and let it go. A held key, not an event: it stays down until released, the edges
come out of the same difference a real key's do, and `isDown`, `pressed`, `released`, `consume` and every
`onKeyDown` handler see it exactly as they see a finger — so a headless test walks a character with
`press('w')`, sixty frames, `release('w')`.

It adds to the real keyboard rather than replacing it. A press and a release in the same frame still report
both edges.

## three.input.movePointer(x, y) / movePointerBy(dx, dy)

Put the pointer somewhere, or move it by a distance — the mouse for a run with no hand on it.

- `movePointer` places it in the rendered image's pixels, the coordinates `pointer` answers in and
  `scene.pick` takes, so a place read off a screenshot can be pressed as it is. It stands in for the window's
  cursor until the real one moves. The first placed frame has nothing to difference against, so its
  `dx`/`dy` are zero.
- `movePointerBy` is a movement and not a place: it adds to `pointer.dx`/`dy` for one frame and leaves `x`/`y`
  alone, which is what a mouse look is built out of and the only way to turn one headless, where there is no
  pointer lock to give. Two calls before one frame are one frame's movement.

## three.input.pressButton(button) / releaseButton(button)

Hold a mouse button and let it go: 0 left, 1 right, 2 middle. Held like a key, so a drag is a place, a press,
another place a frame later and a release, and the press captures — a drag that leaves the widget it began on
stays that widget's. Or-ed with the real buttons.

## three.input.scroll(dy, dx)

Turn the wheel, in notches, positive away from the user. One frame's worth, added to whatever the window turned.

## three.input.releaseAll()

Let go of every scripted key and button and drop the wheel nothing has spent yet — what a test calls between
cases, so a held button does not capture the next case's first press. The pointer stays where it was put.

## three.input.pointerLock

Ask for the pointer, and read back whether the platform gave it. Locked, the cursor is hidden and held in the
window and `pointer.dx`/`dy` come from the mouse itself, so a look keeps turning past the edge of the screen.

```js
three.onClick(() => { three.input.pointerLock = true; });
three.onKeyDown('escape', () => { three.input.pointerLock = false; });
```

A headless run has no window and always reads false, as does a backend with no implementation; nothing throws,
so a game can fall back to a drag-look. `pointer.locked` says the same thing beside the deltas it is about.

## three.onKeyDown(key, fn) / three.onKeyUp(key, fn)

Call `fn(keyName)` once when the key goes down (or up), from inside the frame.

One handler per key per edge — binding again replaces, null unbinds, and up to 32 exist at a time.
Synchronous only, and stopped for good if it throws, exactly as the animation callback is.

Escape is the host's under `--debug`: it closes the window whatever a script binds, so bind a pause menu to
it and test the menu without that flag. In an ordinary run no key is reserved and escape is yours — the same
is true of shift+R, which reloads only under `--debug`.

## three.input.pointer

`{ x, y, dx, dy, inside, down, right, middle, clicked, scroll, scrollX }` — the whole mouse for this frame,
as one reading. Read it in the animation callback.

- `x` and `y` are in the rendered image's pixels counted from its top-left corner, which is what
  `scene.pick(x, y)` takes.
- `dx` and `dy` are how far the cursor moved since the previous frame, in those same pixels — what a mouse
  look is built out of, and not the same thing as differencing `x` yourself, which answers with the frame
  before the one being drawn. The browser calls them `movementX`/`movementY`. They keep reporting while the
  cursor is outside the window, and without pointer lock they stop at the edge of the screen.
- `scroll` is the wheel over this frame, positive away from the user (the opposite of the browser's
  `deltaY`), in notches or fractions of one from a trackpad, with `scrollX` the horizontal half. Both are
  zero on the frames nobody turned it.
- `down`, `right` and `middle` are the three buttons as latches rather than edges; `clicked` is the one edge.
- `inside` is false when the cursor has left the window, and everything is zero when there is no window.

## three.controls.enabled

Whether the mouse still reaches the camera. True by default; false stops the drag, the right-drag pan and the
wheel zoom, and stops the coast a flick leaves behind.

It is for a scene that drives the camera itself — a follow camera, a first-person look — which writes yaw,
pitch and target every frame and would otherwise have the turntable writing them again from whatever the hand
did. `three.camera.orbit()` and `three.camera.frameAll()` are unaffected, because a script writing the camera
on purpose is the thing being enabled rather than the thing being stopped.

A drag in progress is dropped rather than finished, and turning it back on waits for a fresh press instead of
resuming the old one. It reads back what was written to it with no window open, and it survives
`new three.Scene()` — following the camera rather than the background, because a game that took the mouse for
its own camera should not lose it at every level.

## three.onClick(fn)

Call `fn(hit, x, y)` once when the window is clicked, from inside the frame. `hit` is what is under the cursor
— the same intersection `scene.pick(x, y)` answers with, or null for a miss — so click-to-select is one call.

A click is a press and a release in the same place: dragging orbits the camera and does not fire this. One
handler; binding again replaces, null unbinds. Synchronous only, and stopped for good if it throws.

# Physics

## three.physics.add(object, options)

Give an object a body and answer with the object.

The description is `object.body` if it has one and `options` wins over it, so a scene can be described once
and tweaked at the call: `{ shape: 'box' | 'sphere' | 'capsule' | 'hull' | 'heightfield', mass: 1,
friction: 0.5, restitution: 0.2, kinematic: false, trigger: false }`. Mass 0 means static.

`{ gravityFactor: 1, linearDamping: 0, angularDamping: 0 }` are the three knobs a glTF `motion` block
carries and are read only on a dynamic body. `gravityFactor: 0` floats. A damping is a rate per second:
2 leaves e⁻², about an eighth, of the velocity after a second. 0 leaves the world's own light drag, which
keeps 90% a second and is what every body here had before they were options.

The object has to be in the scene already — a body is placed at a world position — and has to be a child of
the scene rather than of another object, because the solver works in world space and a parent transform would
fight it. A group draws nothing and so has no size to take a collider from; give the body to a mesh.

## three.physics.remove(object)

Take the body away, and answer whether there was one. A body removed while it is inside a trigger still emits
its exit event, so a script that destroys something in a trigger volume still hears it leave.

## three.physics.gravity

`[x, y, z]`, y-up, read and written as an array. Set once at boot; it is a world setting and not a transform,
which is why it is not a live Vector3. It is per scene, like the world it belongs to — `scene.physics.gravity`
for one that is not being rendered.

## three.physics.rate

How many steps the world takes a second: 60 by default, 30 to 240, rounded to whole Hz; 0 sets the default
again. A headset game sets the display's rate, so a body, and whatever a hand holds, moves on every frame
instead of every other one:

```js
three.physics.rate = three.xr.refreshRate || 60;
```

Each step costs the same solver time, so 120 costs twice what 60 does. When a frame's steps took longer
on the wall than the time they stepped, the next frame takes one step and drops the rest: the world runs
slower for a moment rather than catching up, which would make the frame longer still. Two worlds stepped at different rates
are different simulations: the same throw lands in a slightly different place. A kinematic body is moved once
per step, an equal share of the way its node went since the last one, so its velocity is the node's own at
any frame rate. Per scene, like `gravity`; a RangeError outside the range.

## three.physics.substeps

How many substeps each step is split into: a whole number from 1 to 32, 4 by default. More is the cheapest
way to a stiffer world, and costs about that many times the solver's time. A tower of 8 cm cubes stands eight
high at 4, fourteen at 8 and sixteen at 16. A soft body's `damping` is applied once per substep, so it damps
harder with more of them. Per scene, like `gravity`; a RangeError outside 1–32.

A body that moves further in a substep than its own half-size is swept along its path first, so a thrown stone
stops at the first thing in its way, still or moving, rather than passing through a thin board between two
substeps; a moving body it hits takes the momentum of the hit. Its turn during the sweep is not, so a long thin
body spinning fast can still clip a corner.

## three.physics.iterations

How many times each substep's constraints are solved: a whole number from 1 to 16, 1 by default. It costs
about that many times the constraint solve. Per scene; a RangeError outside 1–16.

## three.physics.contactMargin

How close two bodies come, in metres, before the solver gives them a contact: 0.005 by default, 0 to 1. A
contact that has not closed yet never pushes, so this is not a gap left between things. It is what keeps a
stack standing while the solver moves the bodies under it, and raising it can help a stack of very small or
very fast things. Pairs closer than half of it count as touching for `three.onContact`. Per scene; a
RangeError outside 0–1.

## three.physics.count

How many bodies the rendered scene's world holds. `scene.physics.count` is any scene's.

## three.physics.velocity(object)

`[lx, ly, lz, ax, ay, az]` — linear in world units per second, angular in radians per second — or null when
the object has no body.

Both at once because a script that wants one usually wants the other; null rather than a throw because this
gets asked in a loop over things that may or may not have bodies.

## three.physics.setVelocity(object, [x, y, z])

Assign a body's speed, in world units per second. This is what a character uses: set it every frame from the
keys that are down, because what you want is a speed.

Only a dynamic body can be given one — a static body's inverse mass is zero so nothing would happen, and a
kinematic body is driven by the transform your script writes so it would be discarded a fraction of a step
later. Both throw and say which.

The solver recomputes the velocity from what actually happened at the end of every step, so this survives one
integration by design.

## three.physics.setAngularVelocity(object, [x, y, z])

Radians per second about each world axis; the vector's length is the rate. Same dynamic-only rule as
`setVelocity`.

## three.physics.applyImpulse(object, [x, y, z], at)

A push, in mass times velocity — so the same impulse moves a heavy thing less, and this is what a jump, a bat
or an explosion wants rather than `setVelocity`. It adds to whatever the body was already doing.

`at` is optional and is an offset from the body's centre in world axes, not a world position: give one and the
push tumbles the body as well as shoving it.

A sleeping body is woken first, so a settled crate and a rolling one answer the same push the same way.

## three.physics.applyTorqueImpulse(object, [x, y, z])

A spin with no shove, so "make this rotate" does not mean solving for an offset and a force that happen to
produce the spin you wanted.

## three.physics.joint(a, b, options)

Bolt two body-backed objects together, and answer with the joint's id — which is what `removeJoint` takes,
because a joint is not a node and has nothing else to be named by.

A joint is a list of limits: some of the joint frame's axes, held to some range. That is glTF's description of
one (KHR_physics_rigid_bodies) and it is what the solver stores, so a limit read out of a `.glb` and a limit
written by hand are the same object.

```js
{ limits: [{ linearAxes: [0,1,2], angularAxes: [0,1,2], min, max, stiffness, damping }],
  axis: [x, y, z], pivot: [x, y, z], stiffness, damping, collide, breakForce, breakTorque }
```

- Axis 0 is `axis` (default `[0, 1, 0]`); axes 1 and 2 are derived perpendicular to it, so a limit naming
  `[1, 2]` means "the plane the axle is normal to" whichever way the axle points.
- No range is a lock. A limit with no `min` and `max` holds its axes at zero, which is glTF's default for both
  and the opposite of what "no limit" sounds like. A hinge is therefore
  `limits: [{ linearAxes: [0,1,2] }, { angularAxes: [1,2] }]` — everything held but the axle.
- A mask of several axes becomes one limit per axis, which agrees with the file format exactly for a lock and
  differs for a range: a box rather than glTF's cone.
- The joint is made where the bodies are — the pivot defaults to halfway between the two centres and the
  relative orientation is whatever they are turned to right now — so place both objects and then join them.
- `stiffness` is a spring constant and 0 is the rigid end: the solver reads it as `(1 / stiffness) / dt²` and
  special-cases 0 to no give, so bigger is stiffer and something felt on a one-kilogram prop is in the low
  thousands. `damping` is carried into the joint and is not read by the solver yet; it is accepted so a limit
  out of a file survives.
- At least one end has to be dynamic. `collide` is false by default, because two things bolted together
  usually overlap where they are bolted.
- A linear axis is a world direction and does not turn with the bodies, so a slider on something that rotates
  is not expressible; angular axes do turn with them.
- `breakForce` (newtons, through the linear limits) and `breakTorque` (newton-metres, through the angular ones)
  are the load the joint breaks at; 0, the default, never breaks. A joint that carries more in any substep is
  removed, `three.onJointBreak` is told, and its two bodies collide again. `jointForce(id)` reads what a joint
  carries, which is how to pick a rating: a 2 kg weight hanging still carries 19.6 N, and an impact that should
  break it reads well above that.

```js
// Blocks welded into a wall that a hard enough hit knocks apart.
three.physics.joint(lower, upper, { type: 'fixed', breakForce: 400, breakTorque: 150 });
three.onJointBreak(({ a, b, force }) => spawnDust(a.position, force));
```

## three.physics.joint (the four shorthand types)

`type` names one of four limit lists, expanded in the prelude, so anything it can say can also be said by hand.

- `'fixed'` welds — every linear and angular axis held. The default.
- `'point'` is a ball and socket — the three linear axes held and nothing else.
- `'hinge'` turns about axis 0 — linear held, angular `[1, 2]` held.
- `'slider'` runs along axis 0 — linear `[1, 2]` held, angular all held.

`range: [min, max]` bounds the one free axis a hinge or a slider has. It is refused on `fixed` and `point`,
which have none, and `[0, 0]` is refused because it would lock that axis and weld the joint shut rather than
bound it.

Give `limits` instead and `type` and `range` are ignored — the list is the joint.

## three.physics.removeJoint(id)

Let one joint go, by the id `joint()` answered with. False when the id names nothing, so removing twice is not
an error.

Removing either body removes the joints holding it, so a script that destroys things does not have to track
their joints as well.

## three.physics.jointForce(id)

What a joint carried in the last physics substep it was solved: `{ force, torque }`, in newtons through its
linear limits and newton-metres through its angular ones. Null once the joint is removed or broken.

The measurement is the solver's own, so it does not change with `substeps`: a 2 kg weight hanging still reads
19.6 N at 4 substeps or 16. While both bodies sleep the joint is not solved and keeps the load it last carried.
A hinge or slider inside its range carries nothing on that axis, so it reads only what its held axes carry.

## three.physics.soft(object, options)

Simulate this object's own vertices as particles held together by the mesh's edges, and answer with the object.
`{ mass: 1, softness: 0, damping: 0.99, volume: false, bending: false, friction: 0.5, restitution: 0.2 }`.

There is no `shape`: a soft body has no collider, because the thing that collides is the drawing. How it
deforms is decided by how the mesh was modelled, and a denser mesh is a more expensive and more detailed one.

- `softness` is XPBD compliance on the links; 0 cannot stretch.
- `volume` holds the enclosed volume, which is a balloon rather than a bag.
- `bending` resists folding, which is what stops cloth creasing flat. Each takes true or a compliance number.

Two things follow that a rigid body does not have. Its transform is the solver's — `object.position` reads
where the particles average out to and writing it throws, so a script pushes one with `pin()` and nothing else.
And it costs a draw call of its own: two copies of one BoxGeometry are one draw, but two soft ones are two,
because each is writing its own vertices.

It is refused on a skinned mesh, whose vertices already belong to its skeleton.

## three.physics.removeSoft(object)

Take the soft body away, and answer whether there was one. The mesh goes back to the shape it was modelled as,
where the last step left it, and the transform is yours again.

## three.physics.points(object, into) / softCount(object)

The particles, in world space, as a Float32Array of `count * 3` — and how many there are.

One particle per distinct point in the mesh, not one per vertex: a BoxGeometry has twenty-four vertices and
eight particles, because a box that shades with hard edges stores each corner three times and the solver has to
treat those as one or the box falls into six loose squares.

This is how a script finds the index to pin — read them and pick by position, since a particle has no other
name. `into` is optional and lets you reuse one array across frames, the way `texture.read` does.

## three.physics.pin(object, particle, at) / unpin(object, particle, mass)

Hold one particle at a world point — or where it already is, with no third argument — and let it go again.

This is the only way to push a soft body: it has no velocity to set and no centre to shove. A pin is absolute
and is reapplied after every substep, so a pin moved each frame carries the body with it, which is how a soft
thing is dragged, thrown or attached to a hand.

`unpin`'s `mass` is what the particle weighs afterwards, and defaults to the body's own per-particle share.

## object.body

What kind of body `three.physics.add` would give this object, and what it gave it:
`{ shape, mass, friction, restitution, kind }`. Set it yourself to describe one, or read it back after `add` to
see the defaults filled in. Null once the body is removed.

## three.onTrigger(fn)

Call `fn({ type: 'enter' | 'exit', trigger, other })` when a trigger body starts or stops overlapping something,
from inside the frame. `trigger` and `other` are the objects, or null for one whose node has already gone.

One handler; binding again replaces, null unbinds. Synchronous only, and stopped for good if it throws — the
same rules `onClick` follows.

## three.onContact(fn)

Call `fn({ type: 'start' | 'end', a, b, normal, point })` when two bodies touch or come apart. Unlike a trigger,
a contact also produced a physical response.

`normal` and `point` describe the touch and mean something only on a start — by the end there is no contact left
to describe. Same registration and same rules as `onTrigger`.

## three.onJointBreak(fn)

Call `fn({ id, a, b, force, torque })` when a joint carried more than its `breakForce` or `breakTorque` and
broke. `id` is what `joint()` answered with, `a` and `b` the two objects in the order they were joined, and
`force` and `torque` the load it broke under. By the time `fn` runs the joint is already gone: `removeJoint(id)`
answers false and `jointForce(id)` null. Same registration and same rules as `onTrigger`, and a
`Class.on('break', ...)` rule hears the same event.

# The camera

## three.camera.attach(object, options)

Follow an object with the camera.

- `{ offset: [x, y, z] }` is added to its world position and becomes the orbit point every frame.
- `{ distance }` is how far behind the eye sits; 0 puts the eye on the point, which is first person.
- `{ lag }` is seconds of catch-up — 0 for rigid, ~0.12 for a camera that trails.

The follow runs last in the frame, after the animation, the solver and your callback, so the camera is never a
frame behind what it is watching.

It owns the orbit point and nothing else: a drag still orbits, the wheel still zooms, `orbit()` still aims, and
a pan stops working because a pan writes the orbit point. The offset is world space, so a camera bolted into
something that rolls is not expressible. `frameAll()` throws while attached rather than being undone a frame
later.

## three.camera.detach() / three.camera.attached

`detach()` stops following and answers whether it was, leaving the camera exactly where the last frame put it.

`attached` is the object being followed, or null — and null is also how you find out that what you were
following was destroyed, because the host drops the attachment silently rather than throwing from inside a
frame nobody called.

## three.camera.orbit(yaw, pitch, distance)

Degrees, degrees, world units. Any argument may be omitted to leave it alone.

## three.camera.lookAt(x, y, z)

Point the turntable at a world position.

## three.camera.frameAll()

Aim at everything in the scene and back off far enough to see it.

## three.camera.position()

The camera eye, in world space — the point a boom of `distance` puts it. Not `target` (what it orbits) and not
writable.

This is the fix for "which way is the camera looking": you cannot read it from the camera itself otherwise,
because `camera.position` and `getWorldPosition()` do not exist.

The convention: yaw is degrees about +Y from +Z, so `orbit(0,0)` puts the camera at +Z looking toward -Z and
`orbit(90,0)` at +X looking toward -X.

## three.camera.forward()

Where the camera looks, as a unit Vector3 in world space, pitch included.

Compute the camera-relative move frame as `forward()` and `right()` rather than by hand — the signs are easy to
get wrong and read back as the character walking sideways.

## three.camera.right()

The camera's right on the ground plane, unit Vector3, y=0 — the "D" key. Flattened so it stays a strafe
direction while the camera is pitched down at a character.

## three.camera.planarMove(fwd, strafe)

The world-space direction for a camera-relative input: `fwd` is the W/S axis (+1 to -1), `strafe` the D/A axis
(+1 to -1). Returns a unit Vector3 (y=0), or the zero vector for 0,0.

One call that keeps a character glued to the camera's forward line instead of drifting sideways:

```js
const v = three.camera.planarMove(fwd, strafe);
player.position.x += v.x * speed * dt;
player.position.z += v.z * speed * dt;
```

## three.camera.ray(x, y)

The world-space ray through a pixel of the rendered image, as `{ origin, direction }` — two Vector3s with the
direction unit length, which is exactly what `scene.raycast(origin, direction)` takes.

This is the question `scene.pick(x, y)` cannot be asked. A pick needs something already under the cursor, so
dragging a piece across bare ground and dropping one where nothing is yet — the two things an editor does most
— have nothing to pick. Both are this ray met with a plane you chose:

```js
const r = three.camera.ray(x, y);
const t = -r.origin.y / r.direction.y;                  // where it crosses y = 0
const on = r.origin.clone().addScaledVector(r.direction, t);
piece.position.copy(on);
```

`x` and `y` are the rendered image's pixels from its top-left corner — the same ones `scene.pick(x, y)` takes,
`three.input.pointer` answers in and `three.renderSize()` counts, so one cursor position feeds both without
conversion. The ray goes through the pixel's centre, which is where the rasterizer decided its colour.

It is the same ray a pick casts rather than a second derivation from `position()`, `forward()` and `fov`, so a
`raycast` on it finds what `pick` finds at that pixel, at the same `distance`. The origin is therefore on the
near plane and not at the eye: what sits in front of the near plane is invisible, and a ray taken from the
picture does not hit it either.

## three.camera.project(point)

The pixel a world point is drawn at, as `[x, y, depth]` — or null when the point is behind the camera.
`three.camera.ray(x, y)` backwards: a point anywhere on the ray through a pixel comes back as that pixel,
so a name drawn at the answer sits where a click picks the thing it names.

```js
const at = three.camera.project([p.x, p.y + 2, p.z]);
if (at) ops.push({ op: 'text', at: [at[0], at[1]], text: actor.name });
```

`x` and `y` are the rendered image's pixels from its top-left corner — what `three.input.pointer`
answers in and what `three.ui.draw` places in at `three.ui.scale` 1. `depth` is world units in front of
the eye along the view axis: what to sort labels by, or fade them with.

It reads the camera as it stands when it is called. The follow `three.camera.attach` sets up runs after
every frame system, so an overlay projected from a frame system trails a gliding camera by one frame —
project from `three.systems.late` instead, which runs after the follow.

Takes a Vector3, an `{x, y, z}` or an `[x, y, z]`. Needs a render target, as `ray` does.

## asset.instantiate(name, { camera: true })

Aim `three.camera` from the file's own camera. `{ camera: 'Camera' }` picks one of several by name.

A glTF camera is an eye and a heading and this one is a turntable, so the import is: look at the point the
file's -Z ray passes the middle of the file at, then orbit back along that ray to the eye. The eye lands
exactly where the file put it, looking exactly the way it looked, which is the whole of what makes the
frame match. The orbit *point* is the part the file does not carry and this chooses — the picture is the
same wherever on that ray it sits, but a drag afterwards turns around it.

`fov` is the file's `yfov` in degrees. Both are vertical: this renderer projects with
`matrix::perspective(fov, aspect, …)`, whose angle is the vertical one, so the conversion is the radians
and nothing else. `roll` comes from the node's up, and is zero for every camera authored level.

**`near` and `far` are not applied.** They are derived here from the orbit distance and the scene's bounds
every frame — which is why `three.camera.near` and `.far` throw on assignment — so a file's fixed pair
would be overwritten before the first draw. `asset.cameras` reports what the file asked for.

An orthographic camera arrives with zeroes for the four lens numbers and leaves the field of view alone;
there is no orthographic projection here.

## asset.cameras

The file's cameras as descriptions, each placed in world space.

`{ name, position, target, up, yfov, znear, zfar, aspect }`. `target` is a point along the node's -Z, at
the distance where that ray passes the middle of the file's bounds. `yfov` is radians and vertical, and
`aspect` is 0 when the file named none, which glTF says means "use the viewport's" and is what this
renderer does regardless.

`node` is `{ index, position, direction, distance }` — the node's world placement, its -Z, and the
distance the target was put at.

The name is the node's, for `asset.lights`' reason and one more: the glTF library's own camera name
borrows from a JSON tree that is freed after the parse.

## three.camera.near / three.camera.far

Where the depth range starts and ends, in world units. Read-only: both are derived, from the orbit distance and
from the scene's own bounds, every time the camera moves.

They are worth reading when something has stopped being drawn — geometry beyond `far` is not dim, it is absent,
and it is culled as well as clipped, so `stats().culledLastFrame` moves too.

# Lights

## three.light.direction / three.light.color / three.light.intensity

The primary directional light — light zero, also called the sun.

`direction` is a world-space surface-to-light vector — the way a face has to point to be fully lit — and is a
live Vector3, so `three.light.direction.y = -1` writes through. It is not normalized, so it reads back as you
wrote it, and a zero one throws rather than making every shaded pixel a NaN.

`color` takes a hex, a triple or an `{r,g,b}` and answers with the triple; `intensity` multiplies it and is how
a light goes brighter than white. Defaults to `[0.35, 0.8, 0.45]`, white, and 1.

## three.light.ambient

The floor a face turned right away from every light gets, 0 to 1: at 0 it is black, at 1 there is no shading at
all and everything is its own flat colour. On `three.light` rather than on each light because it is not a light.
Defaults to 0.25.

## three.light.world

Blender's world colour, as a light: `[r, g, b]` linear, **added** under everything and multiplied by an
occlusion map. Black by default, and a new Scene restores it.

It is not `three.light.ambient` under another name, and the difference is the arithmetic. The floor is a
lerp — a face keeps `ambient` of its own colour where no light reaches it, and the direct term is faded
against it — so raising the floor takes light off the lit side in the same stroke. This is a term that
arrives from every direction at once, which is what a uniform world in a path tracer is, so it lifts the
shadowed side and leaves the lit side where the sun put it. Both exist so that neither has to change
meaning: every scene written against `ambient` renders exactly as it did.

- Takes what `three.light.color` takes — a hex, a triple or an `{r, g, b}` — and answers with the
  triple. Not clamped to 1: a world colour times a strength is a brightness, not a swatch.
- An occlusion map darkens it, exactly as it darkens the floor and the environment reflection, and for
  the same reason: a crevice that cannot see the sky cannot see the world either. A lamp shining into
  that crevice still lights it.
- To match a Blender scene, set it to the world shader's colour times its strength and put the floor at
  zero: `three.light.ambient = 0; three.light.world = [0.028, 0.06, 0.056]`. What is missing after that
  is the global illumination that darkens Blender's crevices, which is what an occlusion map is for.

## three.light.set(direction, ambient)

The sun and the floor at once. `ambient` may be omitted to leave it alone, and it is the floor rather than a
colour — `three.light.color` is how the sun is coloured. `three.lights` is the scene's light registry.

## three.lights

The scene's light registry, including the primary sun at index zero:
`three.lights[0] === three.light`. `length` reports the current count; `max` is the explicit
256-light safety ceiling. GPU storage grows with the number of lights rather than reserving a
fixed array in every frame block.

`add(direction, color, intensity)` and `add({ direction, color, intensity })` add directional
lights. `add({ position, range, color, intensity })` adds a point light; its default range is
10 world units. Point intensity is brightness at one metre, with inverse-square attenuation
and a smooth cutoff at range.

Spot lights additionally take `shape: 'spot'`, an emission `direction`, and
`innerAngle`/`outerAngle` in radians. Area lights take `shape: 'square' | 'rectangle' |
'disk' | 'ellipse'`, `position`, world-space `right` and `up` axes, `width`, `height`,
`range`, and `intensity` in watts. Disk/ellipse dimensions are diameters; area lights emit
toward the negative cross product of right and up.

```js
three.lights.add({
  shape: 'disk', position: [0, 8, 0],
  right: [1, 0, 0], up: [0, 0, -1],
  width: 4.2, height: 4.2, range: 100,
  color: [0.78, 0.86, 0.72], intensity: 1000
});
```

Area diffuse and GGX specular illumination use deterministic 4×4 numerical integration,
with samples outside an ellipse discarded. This is an approximation of the extended emitter,
not a point-light substitution or exact Blender rendering.

Each light carries its own shadow settings — `three.lights[i].shadow` — over the registry's
`three.lights.shadow`.

`add` returns a handle with a stable identity: removing an earlier light does not redirect
a retained handle to another lamp. `remove(index)` or `remove(handle)` closes the packed
list's gap; numeric indices themselves are not stable. Light zero cannot be removed.
Turn it off with `three.light.intensity = 0`. The list is iterable.

Local lights are assigned by GPU compute to a 16×9×24 camera-relative grid with logarithmic
distance slices. Directional lights are evaluated globally. Each cluster holds 64 local
indices; overflow switches that cluster to an all-light reference loop, never silently dropping
illumination. See `stats().clusterBytes` and `stats().clusterOverflow`.

## three.lights.shadow

The shadow settings every local light takes unless it says otherwise. `enabled` and an explicit
`size` are the two that matter; `bias` and `intensity` apply to all of them. An explicit size is
required before enabling.

```js
three.lights.shadow = { enabled: true, size: 512, bias: 0, intensity: 1, maxLocal: 4 };
```

`maxLocal` is how many local lights may hold shadow views at once, 4 by default. The rest still
light the scene and simply have no map to look into — a local shadow lookup is a per-pixel cost,
and a frame with ten of them is paying for the ones whose edges nobody can see.

Which lights keep theirs is a ranking by **how much shadow a light can put on screen**, not by
where it stands: its irradiance at the point the camera is looking at, `intensity ×
window(distance, range) / distance²`, with the same range window the shaders use — so a light
whose reach ends short of the shot scores nothing however near it stands, and one dimmed towards
black gives its tiles up. An area light's power is divided by pi the way the shader's own
`shared_area_shape` divides it, which is what lets a disk of 600 W and a lantern of 3 W be
compared at all: the lantern beside the camera loses to the area light that is actually casting
the yard's shadows. The colour's luminance is in it. A light whose own `shadow.enabled = true`
was set outranks every light that took the default, because that is the script saying which
shadows it came for.

The ranking is held rather than redone every frame, so nothing blinks: a script's writes land on
the next frame, and movement of the camera's focus or of a shadowed light re-ranks only after
about three metres and one second. Lights that lose their shadow release their views —
`stats().shadowViews` is the count.

## three.lights[i].shadow

One light's own shadow, over `three.lights.shadow`.

```js
three.lights[3].shadow = false;                        // lights the scene, casts nothing
three.lights[3].shadow = true;                         // casts, whatever the registry says
three.lights[3].shadow = { enabled: true, size: 1024 };
three.lights[3].shadow = null;                         // back to the registry default
```

`enabled` and `size` read back as what is in force rather than as what was written, so a light
that never says anything answers with the registry's. `resident` is read-only and says whether
the light is holding atlas tiles this frame, which is the half `maxLocal` decides — a light can
be `enabled` and not resident.

The settings live on the light, so they travel with it through a scene switch and survive the
packed list's reordering. Light zero is the sun and is refused here: its map is fitted rather
than tiled, and `three.light.shadow` is where it is set.

## three.lights[i].baked

Whether this light's direct diffuse belongs in the static light cache. `false` by default.

```js
three.lights[3].baked = true;
```

**A baked light is still a light.** The flag says the cache *may* carry it; it is skipped
only where there is a lightmap tile actually holding it. A dynamic receiver, a mesh whose uvs
cannot carry a tile, and every receiver before the first `three.lights.bake()` all shade it in
real time. So setting this and never baking changes no pixel, and setting it back to `false`
puts the light back in the loop everywhere — the atlas is ignored the moment the set of baked
lights stops matching the set the atlas was baked from.

Moving a baked light is a different matter and does not drop the atlas: the tiles inside its
reach are marked dirty and re-baked over the next frames. See `three.lights.bake`.

Only direct diffuse moves into the lightmap. Specular highlights remain in the real-time loop,
because they change with the camera and cannot be stored in a surface texture.

The flag lives in the light's own `meta.w` beside its shadow settings, so it travels with the
registry through a scene switch and neither setting clears the other.

## three.lights.bake

Renders every baked light onto every eligible static receiver into one atlas, so the per-pixel
loop for those lights becomes one texture read.

```js
for (const l of three.lights) l.baked = true;
const { receivers, skipped, texels, bytes, ms } = three.lights.bake();
```

A receiver is eligible when **`mesh.static = true`** and it has coordinates that can hold one
lighting answer per point. The engine first tests its own `TEXCOORD_0` as a layout rather than
a tiling. Three conditions are measured once when the geometry uploads and cached on the mesh:

- it has a `TEXCOORD_0` at all;
- every uv is inside `[0, 1]` (a layout that runs outside it is tiling, and two pieces of
  surface would share texels);
- the uvs do not overlap themselves — the summed area of the triangles in uv against the area
  of the region they actually cover, rasterised, must be at most 1.05.

When those coordinates tile or overlap, the engine also tries each axis projection as a
separate lightmap chart. Uneven terrain and a wall can pass: the surface need not be exactly
flat, but its triangles must not fold over or overlap when seen along that axis. Material maps
still use the original `TEXCOORD_0`; only the lightmap uses the generated chart.

This is the contract rather than a mesh-name list: a mesh unwrapped by hand in Blender and
re-exported joins the bake the moment its UVs pass, and a height field can join without changing
its tiled texture coordinates. `skipped` counts static receivers that do not, and those keep the
full real-time loop for every light, baked ones included — **nothing ever goes dark**.

Each *copy* gets its own tile, not each mesh: two copies of one crate stand in different light.
They stay one draw call.

Built-in materials bake their normal map. Imported `LayeredMaterial` stacks bake through their
generated material program, including blended normal and parallax maps, so the light stored in
the tile matches the normal used by the frame. An arbitrary `ShaderMaterial`, or a layered
material with a custom vertex body, stays real time because the cache cannot infer its displaced
surface or what its output means. Material images are bindless and do not compete with the
lightmap for a per-material sampler slot.

Options and answer:

```js
three.lights.bake({ texelsPerMetre: 8, maxBytes: 64 * 1024 * 1024, budgetMs: 4 });
// -> { receivers, skipped, texels, bytes, ms, dirty, loaded }
three.lights.bake({ load: true, save: true });   // load one if it fits, else bake and write it
```

`texelsPerMetre` is the density on the surface, 8 by default. `maxBytes` is the atlas ceiling,
64 MB by default; tiles are scaled down together until the atlas that holds them fits. The
atlas is `RGBA16F`, eight bytes a texel — a lightmap is a colour attachment first and a sampled
image second, and a shared-exponent format is not required to be renderable. `budgetMs` sets
`three.lights.bake.budgetMs`, below.

```js
const b = three.lights.bake({ texelsPerMetre: 48, budgetMs: 4, progressive: true });
// b.dirty tiles are still to come; save once three.stats().lightmapDirty is 0
```

A whole bake is one submission and one wait, so a large scene holds one frame for all of it —
seconds, long enough for a desktop to call the window unresponsive. `progressive: true` packs
the same atlas but renders only the first `budgetMs` worth of tiles, and leaves the rest dirty
for the catch-up below to finish over the following frames. Those shade in real time until their
tile lands, as any dirty tile does, and the finished atlas is the one a whole bake writes, texel
for texel. `save: true` refuses a progressive bake, because there is nothing finished to write
yet: call `three.lights.saveBake()` once `three.stats().lightmapDirty` reaches 0.

`load` reads a saved atlas first and bakes only if there is none that fits this scene; `save`
writes one afterwards. Either may be `true` for the default path or a path of its own —
`three.lights.saveBake` and `three.lights.loadBake` are the same two verbs on their own.

**Call it after the first frame.** It reads the shadow atlas as that frame left it, so a light
whose shadow was not resident bakes without one — raise `three.lights.shadow.maxLocal` first in
a scene with more baked lights than the four that hold shadows by default.

Built-in materials run through `mesh.slang`'s UV-space bake variant. Supported layered materials
instead compile a bake variant of their generated program, so their blended normal takes part.
Their parallax does not: where a texture slides to depends on where it is seen from, and a tile
is seen from everywhere, so the bake reads every layer at its own uv and moving the camera never
makes a tile stale. Arbitrary shader bodies and vertex displacement are refused as receivers rather
than cached with a different surface.

Area lights are integrated numerically in the bake whatever the frame is using, so the cached
answer is the higher-quality one.

Re-callable — a second bake replaces the first, repacking the atlas from nothing.

### What makes a tile stale

Between bakes the tiles are kept up to date rather than left. Anything that changes the light
on a baked surface marks the tiles it reaches dirty, and those are re-baked over the following
frames:

- **a baked light moving** — its position, direction, range, colour, intensity, area extents,
  or its own shadow settings. Every tile inside the light's reach goes dirty, at both the place
  it left and the place it arrived at;
- **a static receiver moving** — its own tile, plus every tile inside the reach of any baked
  light that reaches it. That second half is deliberately blunt: the thing that changed is what
  the receiver *shadows*, and there is no cheap exact answer to what that is;
- **a static caster with no tile of its own moving** — the same rule. A mesh whose uvs cannot
  carry a tile still casts into the bake;
- **a cached receiver's layered material changing** — its blended normal can change the direct
  diffuse even though the geometry did not. The tile is disabled immediately and rebuilt for the
  new material state;
- **a static receiver's shadow material changing** — because alpha testing decides whether the
  surface casts a shadow. Plain albedo, roughness and metalness are not stored in a tile;
- **a static receiver being added, removed, re-parented, hidden, or joining or leaving
  `mesh.static`** — every tile, because there is no node left to measure the change from.

Changing the *set* of lights marked `baked` is the one thing that does not re-bake: the atlas
stops being read at all until the next `three.lights.bake()`, which is what makes
`light.baked = false` restore the real-time picture byte for byte.

**A dirty tile is not displayed while it waits.** Its receiver falls back to the complete
real-time light loop, so a moved light or a changed layered normal never presents stale cached
diffuse. It returns to the atlas after its tile catches up.

The bake reads the static shadow atlas. Dynamic casters remain live: inside a moving caster's
current shadow-map footprint, affected receivers bypass their cached tile per fragment and use
the real-time light and shadow loop. The rest of a large ground stays cached. Specular highlights
also remain in the real-time loop everywhere because they depend on the view.

```js
three.lights.bake.budgetMs = 4;      // how much re-bake work a frame may do, 4 ms by default
three.stats().lightmapDirty;         // tiles still waiting
```

The catch-up runs at the top of each frame and stops when the budget is spent, always doing at
least one tile. The batch size finds its own level — halved when a batch overran, doubled while
there is room — so a device that bakes slowly does fewer tiles a frame rather than blowing the
budget. On the Evil Forest scene, moving one lantern of range 19 m by 2 m dirties 482 of 2653
tiles and settles in 58 frames at the default budget, against 1.9 s for a bake from nothing.

It also waits one frame before starting: a bake reads the shadow atlas as the last frame left
it, so re-baking in the same breath as the change would cache the shadow of where the light
used to stand. That wait is capped at three frames, so a drag that never pauses still gets its
tiles back.

`stats().lightmapReceivers`, `stats().lightmapSkipped` and `stats().lightmapBytes` report what
the last bake covered, and `stats().lightmapDirty` how much of it is currently stale.

## three.lights.saveBake

Writes the atlas and its tile table beside the game, so a shipped game loads its bake
instead of making one on boot.

```js
three.lights.bake();
three.lights.saveBake();                    // -> { path, tiles, dirty, bytes, ms }
three.lights.saveBake('levels/forest.lightmap');
```

The default path is `bake.lightmap`, resolved as `three.writeText`'s path is, and a folder that is
not there yet is made.

The format is the engine's own, currently version 3 — a header, one record per tile, then the
tiles' texels packed one after another. `.ktx2` is what this project writes for textures and it is the wrong
container here: it holds block-compressed colour where a lightmap is `RGBA16F`, and it has
nowhere to put the tile table. Only the texels a tile actually covers are written, not the whole
square, which on the Evil Forest scene is 9.0 MB rather than the atlas's 32.

A record names its receiver by **node name, mesh index and copy index** — the copy index counts
nodes with the same name and mesh in scene order, so two hundred crates out of one file each
find their own tile. Beside that it holds the tile's rectangle, its texel density, and a fold
over the node's world matrix and material state. The header holds the atlas side, the format,
the set of baked lights the atlas is a sum over, and a hash over the whole payload. Files from
older versions are declined.

## three.lights.loadBake

Reads one back, and answers `null` when there is none that fits.

```js
const loaded = three.lights.loadBake();     // -> { tiles, dirty, bytes, ms } or null
if (!loaded) three.lights.bake();
```

`null` rather than a throw for every way it can decline — no file yet, a file damaged or from
another build, a bake of a different set of baked lights, a bake of a different set of receivers
— because the caller's answer to all of them is the same: bake it now. `three.lights.bake({
load: true })` is that whole sentence.

`dirty` is how many loaded tiles have a different receiver transform or material signature.
Those keep their rectangles but use real-time lighting while they re-bake over the following
frames under `bake.budgetMs`, so a level where one crate was nudged pays for one crate. Where the
camera is makes no difference: a file loads the same under any view. The clean tiles are used as
saved, texel for texel.

On the Evil Forest scene, with all ten local lights baked: **about 50 ms to load, against 1.9 s
to bake**, from a 9.0 MB file, with the frame it produces identical to the baked one pixel for
pixel.

## three.shadows.budget

One shadow manager serves every light type. Directional views, the six views of a point light,
spot views and representative area views occupy tiles in a shared rectangular depth atlas.
A lazy static-cache atlas uses the same allocation and rendering path.

`three.light.shadow` still controls the primary directional fit and quality.
`three.lights.shadow` controls the requested tile quality for the other lights, and
`three.lights[i].shadow` is where one of them disagrees:

```js
three.lights.shadow = { enabled: true, size: 512, bias: 0, intensity: 1, maxLocal: 4 };
three.shadows.budget = { maxViews: 64, maxUpdates: 32 };
```

The budget below is a resource ceiling. `maxLocal` is the policy above it: it decides which
lights are candidates at all, and the budget then decides how many of those fit.

An explicit local size is required before enabling local shadows. The point-light setting is
now a compatibility spelling for the shared manager, not a cube-array allocation.

Local shadows automatically correct receiver depth using the geometric surface normal,
projection depth and texel size. Each filtered sample accounts for the receiver's slope.
Start with `bias: 0`: explicit bias still subtracts from normalized projected depth, so a
large positive value can erase contact shadows, especially far from a perspective light.

The scene-local budget accepts partial, atomic updates:

- `maxViews`: resident shadow views, 1–64; default 64. A point light needs six, admitted together.
- `maxTexels`: total admitted tile texels; default 67,108,864.
- `maxBytes`: atlas allocation budget; default 268,435,456 bytes.
- `maxUpdates`: views refreshed per frame, 0–64; default 64.
- `maxUpdateTexels`: rasterized shadow texels per frame; default 33,554,432.
  A static rebuild plus dynamic overlay counts both passes.

Unchanged valid static views use no update budget. A new or invalid view that cannot be
refreshed is temporarily unshadowed. A combined static-plus-dynamic view instead keeps its
last complete live depth until the budget refreshes it, avoiding light changes when another
cached view rebuilds. Admission favors projected influence and retains a small preference for
cached entries. Requested tile resolution may be reduced to fit the allocation budget.

Mark fixed scenery with `object.static = true`. Stable light identities preserve independent
cached entries across packed-list reordering. Static geometry/material changes invalidate the
cache; moving one light invalidates its own projections. Dynamic casters are rendered over
copied static tiles. Deforming static casters conservatively bypass caching.

Area shadows use a representative 150-degree perspective view from the emitter center. Their
fixed twelve-tap filter grows with the emitter's apparent size, up to six shadow texels, while
fully occluded filter footprints remain dark. This is bounded emitter-aware edge filtering,
not a physical contact-hardening penumbra: it has no blocker-distance search, and receivers
outside the representative view are unshadowed. Shadow `intensity` controls strength, not
softness; reducing it leaves direct light behind every occluder. Area views share the other
lights' storage, caching and rendering machinery.

## asset.instantiate(name, { lights: true })

Populate the light registry from `KHR_lights_punctual` and the private `CUSTOM_lights_area`
extension. The primary directional light becomes `three.light`; local lights are added up
to the registry ceiling, with a warning if anything cannot fit. Spot cones and area
dimensions/orientation are preserved.

The custom Blender exporter writes punctual powers using its existing Blender-watt convention,
rather than standard glTF photometric units. The importer retains the corresponding conversion:
directional intensity is divided by π, and point/spot intensity by 4π². A missing punctual
range is derived using an illumination threshold of 0.01, and then clamped to the distance from
the light to the far corner of the file's own bounds — the light still reaches everything in the
file and nothing beyond it, which keeps a lamp exported in Watts out of every cluster in a small
level. A range the file states is used as it stands. This convention is specific to this
authoring pipeline and is not a general candela/lux conversion.

Area `powerWatts` is passed unchanged to extended-emitter shading. World-space right/up axes
and dimensions are derived from the node transform, including scale. When Blender's **Custom
Distance** is enabled, its cutoff is imported as the area's Forward+ `range`; without an authored
range, the `sqrt(powerWatts / 0.01)` fallback is used, bounded by the file the same way a punctual
light's is. Area source files preserve
square, rectangle, disk and ellipse shapes, dimensions, color, watts, spread and optional range
on roundtrip. Rendering currently assumes one-sided cosine emission; the stored spread parameter
is not a complete implementation of Blender's area-light spread control.

The importer does not enable shadows or set ambient/world lighting. Configure those explicitly.
Environment lighting and tone-mapping exposure still need to match Blender separately.

`scene.export` roundtrips area-light power, dimensions and range through `CUSTOM_lights_area`.
The pre-existing punctual export convention still writes engine intensity directly, so those
values are not an automatic Blender-watt roundtrip.

## asset.lights

The file's light descriptions in world space, including lights not instantiated:

```js
for (const l of asset.lights) console.log(l.name, l.type, l.intensity);
```

Punctual types are `directional`, `point`, and `spot`. Their descriptions contain
`{ name, type, color, intensity, range, node }`; intensity/range are the raw file values.
A spot additionally has `cone: [inner, outer]` in radians.

Area types are `square`, `rectangle`, `disk`, and `ellipse`. They additionally expose
`powerWatts`, `width`, `height`, `spread`, and `range`; zero means the optional range was absent.
`node` contains the glTF node index, position and emission direction, plus area right/up axes.
The light's displayed name comes from its node.

## asset.instantiate(name, { physics: true })

Let the file say what collides.

Every drawable mesh here is collision geometry by default, which is the right answer for a scene a script
builds and the wrong one for a level: the Evil Forest is 580 colliders of which 449 are plants, and a
character sweep gathers every triangle of every one of them. With this on, a node the file gave a
`KHR_physics_rigid_bodies` collider is in the spatial index and **every other mesh of that file is out** —
copies expanded from `EXT_mesh_gpu_instancing` included, since each copy is its own node. So
`three.moveAndSlide` and `scene.raycast` walk the file's collision geometry and nothing else.

A mesh collider reuses the drawn mesh's BVH and costs nothing, which is what a mesh collider means.

Everything else gets a **proxy**: a low-poly mesh of the shape the file named, placed as a child of the
node with `collisionOnly` set — in every query, in no draw list — and the drawing itself out of the index.

- An implicit shape — a box, sphere, capsule or cylinder from `KHR_implicit_shapes` — has no triangles at
  all, and a node that draws nothing is in no query. Each distinct shape in the file becomes one proxy,
  built in the shape's own units and sitting at identity under the node, so the node's world transform
  places and scales it. That is where the soldiers become capsules and the barrels boxes.
- A **convex hull** is the hull of the drawn triangles, built once at load with the same quickhull behind
  `three.physics.add({ shape: 'hull' })` and `new three.ConvexGeometry(points)`. It is smaller and simpler
  than the drawing — a rock of four thousand triangles is a hull of forty — and it is the shape the file
  actually named. One hull per glTF mesh, so forty crates authored from one mesh are one quickhull.

`three.stats()` counts a proxy in `colliders` and in `nodes`, and in none of `drawCalls`, `instances` or
`triangles` — it is a collider that is not a drawing, which is what those numbers should say about it.

### What reaches the solver

The index is the whole of the first half and it needs no bodies. `three.physics` gets the smaller, stricter
half:

- `motion` becomes a **dynamic** body — **kinematic** when `isKinematic` — carrying the file's mass,
  `gravityFactor`, damping and initial velocities. It is the object itself, so `crate.position` is the
  crate's, and it leaves the file's tree to be one: a body's transform is world space, so the node hangs
  off the scene root. Its size comes from the drawing, which is the same mesh the file's implicit shape
  was measured from.
- `trigger` becomes a trigger volume, and a plain collider becomes a **static** body — both as an
  invisible copy standing where the file put it, so the file's tree is untouched. The copy is made from
  the collider's own shape, so what a body rests on and what a sweep hits are the same box.
- **A static body is only made when the file describes something that moves.** A wall exists in the solver
  to hold a body up, so a file with no `motion` and no `trigger` in it — a level, which is the common case
  — gets no solver bodies at all and pays for none. Its colliders are still in the index, which is what the
  character controller reads.
- `physicsMaterial` becomes `friction` and `restitution`.
- `joint` becomes `three.physics.joint` with the file's limits. glTF's limits and this engine's are the
  same description, so nothing is translated; the joint *frame* is the solver's, whose axis 0 is the
  joint's `axis`.
- A **cylinder** becomes a **hull** — the hull of its own proxy lathe, so a sixteen-sided drum rather than
  a capsule with the corners rounded off. The solver holds a box, a sphere, a capsule, a hull and a
  heightfield, and of those only a hull has flat ends and a round side; a capsule wearing the name would
  be wrong at the rim, which is the only place a cylinder is ever stood on. It is still exact in the index,
  where the proxy is the lathe itself.
- **Collision filters are reported, not applied**: there are no layers or masks here to put one in.

Everything that did not fit is named once by `console.warn`, the way the lights import names the lanterns
it could not light.

Without the option none of this happens and the file draws and collides exactly as it always did — no
existing scene changes. It is also a no-op on a file that carries neither extension, which is what a script
that turns it on for a whole kit gets on the pieces nobody authored bodies for.

### Authoring it

In Blender this is the **Rigid Body** panel and nothing else: give a blocking object a **Passive** body and
pick its shape — *Mesh* for ground, walls and props whose triangles are the collision, *Box*, *Sphere*,
*Capsule* or *Cylinder* for the ones a primitive describes better — and leave everything without one. The
exporter writes those as `KHR_physics_rigid_bodies` colliders and `KHR_implicit_shapes` shapes, and the
rigid body world's own settings are never read here. Passive is the important word: an Active body carries
a `motion` and becomes a *dynamic* body in the solver, which for a level means the ground falls.

An object hidden in the view layer exports as `KHR_node_visibility` false, so give it no body either —
otherwise the level has a wall nobody can see.

## asset.extras

The file's own glTF `extras` as a plain object, `{}` when there are none. Every JSON value comes through
as itself — a string, a number, a bool, null, an array or a nested object.

```js
const region = three.load('region.glb');
if (region.extras.version !== 3) throw new Error('re-export the region');
```

Read out of the JSON chunk on the first ask, and cached: the same object every time. This is the root
`extras` object of the file. Blender's exporter writes a *scene's* custom properties on the glTF scene
instead, which this does not read.

## node.extras

A glTF node's `extras` — its custom properties in Blender — on every object `instantiate`, `node` and
their async forms build, as a plain object, `{}` when the node has none. Every JSON value comes through
as itself.

```js
const region = three.load('region.glb');
const root = region.instantiate('region', { physics: true });
root.traverse((o) => {
	if (o.extras.piece) markers.push({ piece: o.extras.piece, kind: o.extras.kind, at: o.position });
	if (o.collisionOnly && o.extras.walk) walkable.push(o);
});
```

Every object a node becomes carries that node's extras: the copies `EXT_mesh_gpu_instancing` places, the
primitives of a mesh with several, and the collider proxies `{ physics: true }` adds. So the object
`three.query.overlap` or `scene.raycast` reports names its tags. Each object has its own copy, parsed once
when the tree is built — writing one copy's tags leaves the others alone. The group `instantiate` wraps
the file in has `{}`; the file's own extras are `asset.extras`.

Only the trees built from a file have it. It is not exported by `scene.export`.

## asset.colliders

What the file said collides, node by node, whether or not any of it ever becomes a body.

```js
for (const c of asset.colliders) console.log(c.name, c.shape, c.mass);
```

`{ node, name, shape, collider, trigger, motion, kinematic, mass, gravityFactor, linearDamping,
angularDamping, linearVelocity, angularVelocity, material, friction, restitution, proxy, filtered }`.
`node` is the glTF node index, which is `object._gltfNode` on an instantiated tree; `name` is the proxy's
name, `"<node>.collider"`; and `shape` is one of `'mesh'`, `'hull'`, `'box'`, `'sphere'`, `'capsule'` or
`'cylinder'`. Every number is the file's own, which for mass, friction and restitution is also this
engine's.

`proxy` says the shape got a collision-only mesh of its own. `filtered` says the file named a
`collisionFilter`, which is kept and not applied: `scene.export` writes it back on the same collider.

`asset.physicsJoints` is the same door onto the file's joints: `{ a, b, pivot, collide, limits }`, with
`a` and `b` glTF node indices and each limit `{ linearAxes | angularAxes, min, max, stiffness, damping }`
— exactly what `three.physics.joint` takes.

Read out of the JSON chunk at load, so it costs no upload, and cached.

## three.light.occlusion

Current-frame depth-based crevice occlusion. It is off by default and affects only indirect light: the ambient
floor, world light, and environment reflection. Direct lights, emissive surfaces, the sky, and UI are unchanged.

Set `three.light.occlusion = true`, or set `{ enabled, radius, intensity, bias }`. `radius` is the world-space
sampling distance and defaults to 1; `intensity` is 0..1 and defaults to 1; `bias` rejects nearly coplanar
neighbours and defaults to 0.02. Each property can also be read and written independently. Enabling allocates a
depth image and an occlusion image, both at half the render size, and adds two passes: the visible geometry
depth-only, then twelve depth samples per half-resolution pixel. The scene then reads the occlusion image once per
pixel. Disabling stops all three costs while retaining the allocations for a later toggle. `stats().occlusionBytes`
reports both images.

Opaque and alpha-tested geometry enters the depth prepass; blended geometry and debug lines do not. A
`ShaderMaterial` with a custom vertex body neither contributes nor receives screen occlusion, because this depth
pass cannot reproduce its displaced geometry. Use authored geometry when its silhouette must participate.
A material's own images cost the fragment stage no sampler, so how many a stack declares no longer
decides whether it receives screen occlusion.

This is a screen-space approximation: off-screen and hidden geometry cannot occlude a surface. Partial
scene viewports currently bypass it; the requested settings are retained for the next full-frame viewport.
Both of its passes are `stats().occlusionMs`; the scene's one read per pixel is in `sceneMs`.

## three.light.shadow

The shadow this light casts, off until you ask. `three.light.shadow = true` turns it on;
`three.light.shadow = { enabled: true, size: 4096 }` sets several at once; and the six properties read and
write one at a time.

- `enabled` — whether the pass runs.
- `size` — texels per side, clamped to 256..8192 and rounded down to a power of two, so it reads back as what
  will be allocated rather than as what you typed.
- `bias` — an extra depth offset in the light's clip space, 0 by default, because each sample is already lifted
  two texels along its own normal. Reach for it in small numbers like 0.0005 if a scene still shows stripes.
- `intensity` — how dark, 0 to 1. 1 takes the whole directional term away and leaves `three.light.ambient`, so a
  shadow is never black unless the ambient floor is.
- `distance` — how far down the view direction the map is fitted, in world units. 0 (the default) means five
  times the camera's own orbit distance, derived every frame.
- `follow` — whether the map is fitted around what the camera can see, or around the whole scene. True by
  default, and true is what makes shadows sharp.
- `focus` — explicit world-space focus sphere `{ center: [x, y, z], radius, stable? }` overriding `follow` and
  `distance`, or `null` to clear it. Set `stable: true` to keep `SHADOW_FIT_SLACK` hysteresis while moving the
  focus center with a walking player.
- `minCasterTexels` — minimum rigid caster bounding radius in shadow texels (0 disables size culling).
- `far` — optional whole-scene far sun cascade, `null`/`false` (off) by default. Pass `true`, a tile size
  (e.g. `2048`), or `{ size, blend, minCasterTexels }`. The far cascade is fitted to the whole scene and stays
  static-cached across camera motion while the near cascade tracks the player or view, seamlessly blending across
  the near tile's edge (`blend`, `0..0.45`, default `0.12`).

`distance` is the sharpness knob and it beats `size`: the map covers a square this wide, so halving it is worth
quadrupling `size` and costs nothing. Try roughly the distance shadows are worth having, and watch for the line
across the ground where they stop.

`follow` is the knob for the other cost, and the cost is a *rebuild*. A cached shadow map is a picture in one
projection, so whenever the fit moves far enough to matter every static caster is drawn into it again — on a
forest that is 39 draw calls over 4,800 instances and 0.27 ms against a 0.10 ms steady pass, which reads as a
stutter while the view is being dragged. `three.light.shadow.follow = false` takes the camera out of the fit
entirely: the map covers the level, and it is rebuilt when the light turns, when the level's bounds change and
when something marked `static` moves. What it costs is texels — a 224-unit village at `size: 2048` is 11 cm a
texel fitted whole and 2 cm fitted to a 40-unit view — so it is the trade a big level with a moving camera makes
and a small one does not.

`three.light.shadow.fit` reads back where the map actually landed: `{ live, center, extent, near, far, texel }`,
in world units, for the last frame. Read `extent` first — `extent / size` is the world size of a texel, and that
is what decides whether an edge reads as a shadow or as a staircase. `live: false` means no pass ran.

Nothing is allocated and no shader compiled until the first frame with it on; turning it off costs nothing and
keeps the map for next time; and activating a scene — which `new three.Scene()` does — turns it off.

Everything opaque casts and everything shaded receives: there is no per-object `castShadow` or `receiveShadow`,
because two copies of one mesh disagreeing about it would be two draw calls. `material.castShadow = false` is
the switch instead, since every copy shares its material. Glass casts nothing and neither do debug helpers.

There is one map, fitted around the whole scene every frame, so blocky shadows mean a large scene rather than a
small map. While the pass is on the camera frustum stops culling, because a caster you cannot see still throws a
shadow into the frame — so `stats().culledLastFrame` reads 0 and `stats().shadowDraws` is what the pass cost.

The way to make that pass cheap is `object.static = true` on whatever will not move again: static casters go into
the map once and are kept, and each frame after draws only the movers. It costs no draw call in the colour pass.
See the static-casters topic.

On a Quest the expensive half is not the pass but the reading. At a desk every shaded pixel reads four texels,
each compared at the depth the receiver's own plane has there, which keeps a slope clean when the texels are
coarse. The headset reads one tap of the same 2x2 filter at one depth: on the game's table that was 3.2 ms of a
7.7 ms frame against 1.0 ms, with no difference to see at a table's shadow distance. A slope that shows stripes
there wants a smaller `distance` or a little `bias`.

# Materials

## material.repeat / material.offset

How the map is laid across a surface. `repeat` is `[u, v]` — or one number for both — and is how many times the
image is tiled; `offset` is `[u, v]` in whole repeats, for shifting it.

Without this a surface maps its texture exactly once, so texel density is a function of how big the mesh is and
a 128px image across 100 units is a smear.

On the material, not on the texture as in Three.js: textures here are deduplicated by content across every file,
so a transform on the texture would change every unrelated surface that used the same picture. Two densities of
one image is two materials, which is what they already had to be.

A repeat of zero throws — it maps the whole surface onto one texel.

## material.uvVariants

One uv transform per copy, picked by `mesh.variant` — up to eight rows of `[offsetU, offsetV, turns,
flip]`, and the cheapest way to stop a row of one shape reading as a row of one picture.

Copies of a mesh sharing a material are one draw call, and the two things they may disagree about are
`color` and `variant`. This gives the second one a meaning on every material rather than only inside a
ShaderMaterial body: ten crates out of one kit wearing one sheet are still ten instances and one draw
call, and no two of them alike.

```js
const material = new three.MeshLambertMaterial({ map: sheet });
material.repeat = [1, 1 / 8];            // one strip of a trim sheet
material.offset = [0, 2 / 8];
material.uvVariants = [[0, 0], [1, 0], [2, 0, 0, 1], [3, 0, 0, 1]];
crate.variant = i % 4;                   // four crates, four windows of the strip
```

A row is the eight symmetries of a square and a slide, and deliberately not a free rotation. `turns`
is quarter turns about the middle of the face, 0 to 3; `flip` is 1 to mirror u, 2 to mirror v, 3 for
both. Those are the transforms that leave a unit square a unit square, so whatever band `repeat` then
maps into is still that band — which is what lets a trim sheet's strip survive one, and what a
rotation of 37 degrees would walk straight out of. A body that wants a free rotation has `s.variant`
and a table of its own.

`offsetU` and `offsetV` are in the mesh's own uv, **before** `repeat` scales them, so 1 is one whole
face however many times the image tiles across it. The whole row is applied before `repeat` and
`offset` rather than instead of them, and a row of all zeroes is the identity — which is what a copy
you want left alone gets.

A variant past the last row is the last row, exactly as it is for a ShaderMaterial's uniform table;
the two are one channel indexing two tables and they need not be the same length. `null` or `[]`
clears it. Eight is the ceiling because the table travels in every draw record.

## material.stochastic

Sample this material's maps so that they stop repeating.

Three taps of each image at three per-cell random offsets, blended over a triangular lattice, so two
neighbouring repeats read different parts of the picture and there is no period for the eye to find.
No second image, no mask, no authoring — `material.stochastic = true` is the whole of it.

Where `uvVariants` breaks up a row of copies, this breaks up one surface, and a ground plane at
`repeat = [20, 20]` is what it is for.

**Two things it is not for**, and both follow from the same sentence — it samples somewhere else in
the image and blends the answer in.

- A texture with structure in it. Concrete, plaster, dirt, rust, gravel and noise are what it is for;
  over brick or tile the courses cross each other.
- A material that windows into an atlas or a trim sheet. `repeat` and `offset` are what keep such a
  material inside its strip, and these offsets are added after those, so a strip an eighth of a sheet
  tall is left several strips behind — a brick band comes back showing the tile band. It assumes the
  whole image tiles over this surface, which is the case it exists for. `uvVariants` is the one that
  is safe on a sheet, because every transform in a row is a symmetry of the unit square and lands back
  in the same band.

All four maps or none: albedo scattered one way and the normal another is a surface whose colour and
whose relief disagree about where they are. A ShaderMaterial's own `map` obeys it too, and a body
sampling its own declared textures calls `stochastic_sample(image, uv)` for the same thing.

It costs three taps instead of one, and it flattens contrast a little where three cells overlap — and
a distinctive mark in the image turns up about three times as often, at a third of the strength,
which is the same fact seen from the other side. The version that does not do that wants a histogram
of the image built ahead of time, which is a build step rather than a sampler.

## material.castShadow

```js
grass.material.castShadow = false;
new three.ShaderMaterial({ fragment, castShadow: false });
```

Whether this material's geometry goes into the shadow maps, the sun's and the lamps'. True by default. Turn it
off for cover too small and too many to be worth a place in the map: grass, flowers, wheat. The surface still
receives shadows.

On the material, not on the object as in Three.js: every copy of a mesh shares its material, so copies can't
disagree and no draw call splits (see shadow-cast-receive in differences.md). A copy the camera can't see is
not kept for the pass either, so it saves the cull as well as the draw. Changing it rebuilds the cached static
maps.

## mapped_normal(s, texel) — normal maps in a ShaderMaterial

A tangent-space normal map applied to a surface. In a fragment body:

```slang
float3 n = mapped_normal(s, s.textures.bumps.Sample(s.uv).rgb);
return standard(s, s.albedo, n);
```

`bumps` is one of the material's declared textures, and `texel` is the map's rgb exactly as sampled — the decode
from [0,1] to a direction happens inside, which is why the map has to be loaded with
`{ colorSpace: three.LinearSRGBColorSpace }`.

A mesh loaded from a glTF with a TANGENT attribute is mapped in the frame the file carries (`s.tangent`, which
is zero otherwise), and the result is the one the map was authored against. Any other mesh has no tangents,
so the frame is rebuilt per pixel from screen-space derivatives of the world position and the uv. That is what
makes it work on any textured mesh, including a generated PlaneGeometry, and it is also its two limits: a mirrored uv island comes out mirrored
rather than flipped, and a face with degenerate uvs gets the interpolated normal back unchanged.

Fragment stage only — calling it from a vertex body is a compile error, because there are no derivatives there.

A `MeshLambertMaterial` needs none of this: `material.normalMap = bumps` puts the same frame on the built-in
shader, compiling nothing. This is the door for a body that wants the normal for something else — blending two
maps, bending a reflection, feeding its own lighting.

## new three.MeshLambertMaterial({ map, normalMap, metalnessRoughnessMap, aoMap, side })

The built-in shader with an image. Compiles nothing, needs no Slang, and cannot fail with a shader diagnostic —
this is the way to put a picture on a shape. With no map it is a side and nothing else, which is the cheapest
skydome.

Four images rather than one: the base colour, a normal map, glTF's packed metallic-roughness pair (green is
roughness, blue is metalness, and both multiply the material's own numbers) and an occlusion map, whose red
channel darkens the ambient floor and the environment reflection and never the lights. The last three are data
rather than pictures and have to be loaded `{ colorSpace: three.LinearSRGBColorSpace }` — assigning an sRGB
texture throws.

## material.map

The base colour image, or null. The material's map wins over whatever texture the mesh itself carries, so a
glTF's own image can be overridden and cannot silently override yours.

A mesh with no uvs shows nothing: every parametric shape and every glTF mesh has them, a ConvexGeometry does not
— on one of those the map is set, correct, and invisible.

## new three.ShaderMaterial({ fragment, uniforms })

Compile a fragment function into a material. Uniforms are at most 104 bytes in total (26 floats); each is a
number or an array of up to four numbers.

## mesh.material

Assign a MeshLambertMaterial or a ShaderMaterial, or null for the default shader. Meshes sharing a mesh ref and
a material are one draw call; giving two of them different materials makes two.

## material.dispose()

Give back the reference this handle holds, and with it the pipeline the material was compiled into.

Not a free: the material goes when no mesh names it either, so disposing while a mesh still draws with it leaves
that mesh correct and collects the material when the mesh goes.

Call it on a ShaderMaterial you are done with — an agent iterating on a shader compiles a new pipeline every run,
and without this they accumulate for the life of the process. Disposing twice does nothing; using a disposed
material throws. The default and line materials are shared and cannot be disposed.

`stats().materials` is how you watch it work, and the host prints a line naming the count once it passes 64.

## material.uniforms.<name>

Read or write a uniform. Writing takes effect on the next render.

Only names declared at construction exist; assigning to any other name throws. A uniform declared as a table is
written a row at a time — `material.uniforms.palette[1] = [0, 1, 0]` — or all at once.

## mesh.color

This copy's own tint, multiplied into albedo. `[r, g, b]`, `[r, g, b, a]`, `{r, g, b}` or a hex number like
`0xff8800`.

Costs no draw call: copies of one mesh may all differ. Works with no material at all, and reaches a `shade()`
body as `s.color` with albedo already tinted.

The fourth channel fades this copy when — and only when — its material was built transparent: it multiplies the
material's own opacity, so one of a thousand copies sharing a draw call can be half there while the rest are
solid. On an opaque material the alpha is discarded by the pipeline and changes nothing.

## mesh.variant

Which row of the material's uniform table this copy draws with, as `s.variant` in the body. Costs no draw call
either.

Zero and meaningless until the material declares a table; past the end it is clamped to the last row rather than
reading rubbish.

## three.NoBlending / three.NormalBlending / three.AdditiveBlending

The values `material.blending` takes — 0, 1 and 2, Three.js's numbers again.

`NormalBlending` is what `{ transparent: true }` means and is what glass, water and a foliage card want.
`AdditiveBlending` never darkens what is behind it and is what fire, a glow and a beam want.

Both are decided when the material is constructed and neither can be assigned afterwards: this device bakes
blending into the pipeline, so changing it is building another material, which is one line.

Three things follow, worth knowing before a scene is built on them:

- Transparent draws are sorted farthest-first against the near plane and drawn after every opaque one, so glass
  shows the wall behind it.
- Copies inside one instanced bucket are not sorted against each other — they are one draw call, and the depth
  order within it is whatever the vertex order is. Three.js's per-object sort has the same limit, and the fix in
  both is to space the panes out or split them.
- A transparent frame may issue more draw calls than `stats().drawCalls` reports, deliberately: depth
  interleaving splits buckets and the split depends on where the camera is, so `stats()` answers what the scene
  costs rather than what this angle cost. The number is a floor, never an over-estimate.

## three.FrontSide / three.BackSide / three.DoubleSide

The values `material.side` takes — 0, 1 and 2, the same numbers Three.js gives them.

`BackSide` keeps the back faces, which is what makes a sphere visible from inside: it is how a skydome is built,
and scaling one by -1 instead does nothing, because a negative scale does not reverse a triangle's winding.

`DoubleSide` keeps both and is what a plane seen from either direction wants — a flag, a leaf card, a piece of a
wall you can walk past.

A back face is shaded with its normal turned toward the camera — Blender's rule, and every other renderer's. The
side you can see is the side the light has to reach, so a leaf card, a sheet of cloth or a wall a file wound
inside-out lights and self-shadows the same whichever way its triangles happen to face. Only `DoubleSide` ever
draws a back face, so this changes nothing a `FrontSide` material does.

# Textures

## texture.read(into)

The pixels, copied back off the device: a Uint8Array of `width * height * 4` RGBA bytes.

The bytes that went in, not the ones the shader sees — the copy converts nothing, so a DataTexture reads back
byte-for-byte identical to the array it was built from and a PNG reads back as its own pixels; the sRGB decode
happens at sample time and is not in here.

`into` is optional and lets you reuse a buffer. This copies off the device and waits for the queue, so it belongs
at load or in a test rather than in a frame. It is also what makes a texture testable and what lets
`scene.export` write a generated one.

## three.texture(path, options)

Decode a PNG, JPEG or KTX2 and upload it, answering with a Texture. Synchronous.

A KTX2 may hold Basis (ETC1S or UASTC, which is what KHR_texture_basisu means) or an ordinary Vulkan format,
compressed or not, and a `.glb` whose textures are KTX2 loads with them. The format comes from the file's first
bytes rather than its name.

It reaches the device as blocks wherever it can. A BCn, ETC2 or ASTC file lends its own, untouched. A Basis one
is transcoded to BC7, keeping the mip chain the file carries — a quarter of the memory the same image cost as
RGBA8. No device samples ETC1S or UASTC, but both are BC7's own shape, so the transcode rewrites each block as a
BC7 block instead of decoding and re-encoding: a 1024x1024 image with its eleven levels is tens of milliseconds.

A mobile GPU — the Quest's among them — samples no BC format, and there the two kinds go two ways:

- UASTC becomes ASTC 4x4. A UASTC block is an ASTC block in another layout, so that rewrite is lossless and
  costs the same byte a texel.
- ETC1S becomes ETC2. An ETC1S block is an ETC1 block, which ETC2 reads unchanged, so the colour is exact: an
  opaque image goes as ETC2 RGB at half a byte a texel, and one with alpha as ETC2 RGBA, whose EAC alpha lands
  within 3 of the file's. A device that samples ETC2 takes an ETC1S image that way even when it has BC7 too.

A file written without mips still gets a chain: its own base is mapped and the levels below are built and
encoded, which for ETC2 costs about what it does for BC7. Anything else, and a device that can sample none of
these, arrives as RGBA8 with a chain built on the device.

One image at a time is what a path costs. A `.glb`'s own images are not: `three.load` transcodes every one the
file names at once, across every core, before any material asks for one, which is what keeps a scene of sixty of
them near a second rather than near five.

Deduplicated by the decoded image, so the same picture reached by two paths — or by a path and a `.glb` — is one
upload, and `three.stats().textures` counts it once.

`options` is `{ colorSpace, generateMipmaps, filter, layer }` and nothing else; an unknown key throws rather than being
ignored, so a Three.js line carrying `magFilter` or `wrapS` is told so instead of quietly doing something different.
`layer` (default `0`) selects an array layer of a multi-layer `.ktx2` (such as a packed PBR material); passing `layer > 0`
for a PNG, JPEG or out-of-range KTX2 throws. When `scene.export()` writes a texture loaded from a multi-layer `.ktx2`,
it extracts that single layer as a standalone `.ktx2` without re-encoding.

## three.materialPack(path, options)

Load a packed multi-layer `.ktx2` material whose `three.layers` metadata names each layer's colour space and channel
layout (for example `srgb rgb=basecolor a=height; linear rgb=normal a=roughness`). Each layer is uploaded once in its
declared colour space (BC7 on desktop, lossless ASTC 4×4 on Quest for UASTC packs).

`options` accepts `{ generateMipmaps, filter }`. The returned handle holds:

- `path`, `layout` (the `three.layers` string, or `null`), and `layers` (`[{ index, texture, colorSpace, channels }]`)
- `map`, `normal`, `height`, `roughness` (the `Texture` for each named map, or `null`)
- `heightChannel`, `roughnessChannel` (the channel name from `three.layers`, such as `'a'`)
- `channel(name)` — returns `{ texture, layer, channel }` for any map named in `three.layers`, or `null`
- `dispose()` — disposes all layer textures loaded by this pack

## three.SRGBColorSpace / three.LinearSRGBColorSpace / three.NoColorSpace

Which space a texture's bytes are in, passed as `three.texture(path, { colorSpace })`. This is the difference
between a colour map and a normal map.

- `SRGBColorSpace` is the default and is right for anything an artist looked at while making it — a base colour,
  an albedo, a photograph.
- `LinearSRGBColorSpace` is for a map whose channels are numbers rather than colours: a normal map's xyz, a
  roughness or metalness or occlusion map, a height field, a lookup table.
- `NoColorSpace` is Three.js's other spelling of linear and is the same image here.

Neither mistake reports an error: a colour map loaded linear is washed out and reads as a lighting bug, and a
normal map loaded sRGB goes soft and reads as a bad bake.

The colourspace is part of a texture's identity, so the same file loaded both ways is two uploads on purpose.

## three.LinearFilter / three.NearestFilter

Which sampler a texture is read through, passed as `three.texture(path, { filter })` or
`new three.DataTexture(data, w, h, { filter })`. It is one knob, decided at upload.

- `LinearFilter` is the default and is right for a picture of something: it blends neighbouring texels, which
  is what a photograph wants and what stops a textured floor shimmering.
- `NearestFilter` reads each texel as a square, which is what pixel art, a sprite sheet and a shader-indexed
  table want. One bright texel in a lookup table magnified under linear is a soft square the size of everything
  beside it — the symptom this exists to prevent.

Like the colourspace it is part of a texture's identity: the same pixels asked for both ways are two uploads,
because sharing a slot would hand whichever caller came second the other one's sampler.

## new three.DataTexture(data, width, height, options)

Upload pixels a script generated. Rows run bottom-to-top, four bytes per pixel.

The bytes are read and copied inside the call, so the array is yours again immediately. Wrong byte counts are
refused with the arithmetic in the message rather than uploaded skewed.

`options` is `three.texture`'s; a generated lookup table wants
`{ colorSpace: three.LinearSRGBColorSpace, generateMipmaps: false, filter: three.NearestFilter }` — the mips
off so the table is not blurred, the filter nearest so one texel is one texel.

## texture.levels and texture.generateMipmaps

How many mip levels the image got, and whether that is more than one.

A full chain is built by default, which is what stops a textured floor shimmering as the camera moves — without
one, every sample comes from the full-resolution image however few pixels the surface covers.

Both are read back off the upload rather than echoed from what you asked for, so a device that cannot filter the
format reports false here having been passed true. Pass `{ generateMipmaps: false }` for pixels meant to be
indexed exactly rather than sampled at a distance.

## texture.dispose()

Give back the reference this handle holds. Not a free: the image goes only when nothing names it, so disposing
while a material still draws with it leaves that material correct. Disposing twice does nothing; using a disposed
texture throws.

# Post-processing

## three.setPost({ fragment, uniforms, textures })

Run one shader over the whole finished frame. `fragment` is the body of `float3 post(Post p)`, returning
linear rgb: only its statements — `fragment: 'return p.color * 1.2;'` — or the whole function with any helpers
beside it.

`Post` carries:

- `color` — this pixel of what ran before this pass, already decoded to linear. The rendered scene, for the first
  pass of a chain.
- `scene` — this pixel of the rendered scene whatever has run since; equal to `color` on the first pass.
- `uv` — 0..1 across the frame, (0,0) top left. On a headset the frame is one eye: see the headset.
- `resolution` — the frame in pixels. `1.0 / p.resolution` is one texel, which is what a blur steps by.
- `time` — seconds since this shader was set, on the game clock, so a paused world has a still chain.
- `depth` — how far this pixel is from the camera, in world units along the view direction. Already linearized,
  which is the point of it: the raw device depth spends half its range on the first few percent of the frustum,
  so fog, depth of field and distance-aware edges written against it bunch up against the camera. A pixel nothing
  was drawn into reads as the far plane.
- `tap` — another pass's output, which only `three.addPass` can fill. See its `reads`.

There are no normals and no motion vectors.

`p` gives you this pixel; the two images behind `color` and `scene` are also in scope as samplers named `prev`
and `scene`, so a body that needs the neighbours reads `prev.Sample(p.uv + off)` — which is what the texel step
is for, and the whole of how a blur is written.

Each uniform is a field of `p.uniforms` — `p.uniforms.gain` — so `time` or `color` is a fine name and does not
touch `p.time` or `p.color`; only a shady keyword is refused. They are at most 104 bytes in total (26 floats), each a
number or an array of up to four numbers, and not a table — a post pass draws one triangle over the whole frame,
so there are no instances for a row to belong to.

`textures` is a ShaderMaterial's, spelled differently: `{ grade_lut: tex }` declares a Sampler2D the body reads
by that bare name, up to four, and a name the post template already declares — `scene`, `prev`, a helper — is
refused, with no binding number written anywhere. They are what a frame cannot supply about itself — a ramp to grade
through with `grade_lut.Sample(float2(p.color.r, 0.5))`, a noise field to distort or dither by, a mask that says
where the effect applies. Tile one by the frame rather than by uv, `p.uv * p.resolution / 256`, or it stretches
with the window. A sampler you leave null reads white.

It compiles on the call, so a bad body throws here carrying the Slang diagnostic with `post:<line>` counting the
lines you wrote; a failed set leaves the previous chain running, so it is the old shaders or the new one and
never neither. Needs a GPU device.

It applies identically to the window, to `three.render()` and to every screenshot — there is one recording path
and the branch is inside it. `post()` returns rgb and never alpha: a screenshot forces alpha opaque anyway, so a
body that could dim it would make the window and the file disagree.

`setPost` replaces the whole chain (the old pipelines are retired for you) and `three.addPass` adds to it. The
chain belongs to the renderer rather than to the scene, so it survives `new three.Scene()` and outlives the
script that set it. `three.setPost(null)` is the only thing that clears it.

## three.addPass({ fragment, uniforms, textures, reads })

Put another full-screen pass at the end of the chain. The same spec `three.setPost` takes and the same handle
back; the difference is what the body reads.

`p.color` is what the pass before this one wrote, and `p.scene` is the frame as the geometry left it. Those two
are the dependency model, and between them they cover most of what a multi-pass effect wants: bloom is
`blur(bright(scene)) + scene`, which is `p.scene` three passes later.

`reads` is the third source, for what they do not cover: hand it the handle an earlier `addPass` gave you and
that pass's output arrives as `p.tap`.

```js
const bright = three.addPass({ fragment: threshold });
three.addPass({ fragment: combine, reads: bright });
```

That is the pass in the middle of a chain that two later passes both want, or a mask one pass built for another
to apply. The sampler is in scope as `tap_image` (not `tap`, which is a word bodies use) for reading a different
pixel of it.

It costs the tapped pass an image of its own — the chain ping-pongs two between passes and a tapped one cannot be
overwritten — so it is one allocation per distinct pass tapped and nothing for a chain that taps none.

`reads` must name a pass already in the chain; a later index or a cycle throws. It belongs on `addPass`, never on
`setPost`, which is always the first pass and has nothing before it. Leave it out and `p.tap` is the rendered
scene, the same as `p.scene`.

Everything between passes is linear float rather than 8-bit, so a pass may return values above 1 and the next one
still sees them; the display encode happens once, after the last pass.

Adding to an empty chain is exactly a `setPost`. It does not invalidate handles you already hold — earlier passes
keep their index and their shader — which is what lets a script animate every pass at once. There is no
`removePass`: dropping one out of the middle would renumber the handles after it, and a `setPost` followed by the
`addPass` calls you want is the same effect said in a way that cannot leave a handle pointing at somebody else's
shader.

## three.addPass({ compute, uniforms, textures, reads, images, threads })

A post pass that is a compute shader rather than a function per pixel — the same chain, the same `reads`, the
same live `uniforms` and `textures`, and `three.setPost({ compute })` works the same way. Reach for one when
an effect is not a function of one pixel: a blur that shares the texels it loads across a workgroup instead
of sampling each one nine times, a scatter that writes somewhere other than where it reads, a reduction over
the whole frame.

```js
three.addPass({
	compute: `
shared float3 row[66];

fn void main(PostThread t) @compute @threads(64, 1, 1)
{
	int2 px = int2(t.id.xy);
	int last = int(resolution().x) - 1;
	row[t.local.x + 1u] = color_at(int2(min(px.x, last), px.y));
	if (t.local.x == 0u) row[0] = color_at(int2(max(px.x - 1, 0), px.y));
	if (t.local.x == 63u) row[65] = color_at(int2(min(px.x + 1, last), px.y));
	barrier();
	if (!inside(px)) return;
	uint i = t.local.x + 1u;
	output[px] = float4((row[i - 1u] + row[i] + row[i + 1u]) / 3.0, 1.0);
}`,
});
```

The body is the whole entry point, `fn void main(PostThread t) @compute @threads(x, y, 1)`, with any helpers
and `shared` arrays beside it. The engine reads the workgroup back out of it and dispatches enough to cover
the frame. `t.id.xy` is the pixel, `t.local` is the thread within its group and `t.group` is the group.

What a fragment body gets as `Post p`, a compute body calls by name:

- `output` — the pass's destination, an `rgba16f` image the size of the frame. Write every pixel:
  `output[px] = float4(c, 1.0)`.
- `color_at(px)`, `scene_at(px)`, `tap_at(px)` — one pixel of what the pass before wrote, of the rendered
  scene, and of the pass named by `reads`, exactly. `sample_prev(uv)`, `sample_scene(uv)` and `sample_tap(uv)`
  are the same images filtered at a uv, clamped at the edge. `prev`, `scene` and `tap_image` are the samplers
  themselves.
- `depth_at(px)` — `p.depth`: how far the surface at that pixel is from the camera, in world units.
- `resolution()`, `time()`, `uv_of(px)` — the frame's size in pixels, seconds since the pass was set, and the
  pixel's centre as a 0..1 uv.
- `uniforms()` — the pass's uniforms, `uniforms().gain`.
- `inside(px)` — whether a pixel is in the frame.

Three rules a fragment body never meets:

- **No `Sample`.** It takes its level from screen-space derivatives, which a compute shader does not have;
  read with `color_at`, `sample_prev` or `.sample_lod(uv, 0.0)` instead.
- **Guard the edge.** A dispatch is whole workgroups, so the last row and column of groups run past a frame
  whose size is not a multiple of `@threads`. `if (!inside(px)) return;` — after any `barrier()`, because a
  barrier the whole workgroup does not reach is undefined.
- **Write `output`, or it is a side pass.** A compute pass that never stores to `output` writes only its own
  `images` and leaves the frame as it found it: the pass after it reads what it read. A side pass cannot be
  named by `reads`, and one that writes nothing at all is refused.

`threads: [x, y]` dispatches over that many threads instead of the frame — a reduction over a 256-bucket
histogram is `threads: [256, 1]`. A pass that writes `output` over a smaller grid leaves the rest of the frame
undefined, so leave it out on those.

## pass images

`images` gives a post pass storage images of its own, which keep what they hold from one frame to the next — a
history a temporal effect reads back, a histogram one pass builds for the next to read. Each is a format, or
`{ format, size, clear }`:

```js
const histogram = { format: 'r32ui', size: [64, 1], clear: 'frame' };
three.addPass({ compute: countLuminance, images: { histogram } });   // a side pass: writes only the histogram
three.addPass({ compute: applyExposure, images: { histogram } });
```

- `format` — a storage format as the shader spells it: `'rgba16f'`, `'rgba8'`, `'r32f'`, `'r32ui'`, and the rest
  `three.compute.limits.storageImageFormats` lists.
- `size` — `[width, height]`, or left out for the frame's own size, which follows the frame when it resizes.
- `clear` — `'never'`, the default, keeps the image between frames; `'frame'` zeroes it at the start of every
  frame, for an accumulator that is about one frame.

The body reads and writes it by name as an `image2d<format>`: `history[px]`, `history[px] = v`,
`InterlockedAdd(histogram[int2(bucket, 0)], 1u)` on an `r32ui` one. Every image starts at zero.

**One name is one image.** Passes that declare the same name, format and size share it — that is how one hands
another something that is not a frame — and a pass that declares it differently is refused naming both. The
image lives as long as some pass declares it. `three.setPost` with the same declaration keeps it, so editing a
temporal effect's body live does not throw its history away.

A pass may declare four; a compute pass writing the frame has spent one of the device's guaranteed four on
`output`, so three is the portable count. A fragment pass may declare images too, and store to them where the
device lets a fragment shader store at all.

## three.toneMapping

The curve the finished frame ends on: `'none'`, `'agx'` or `'agx-blender'`. Anything else throws.

`'none'` is the default and is the identity — the chain hands its linear values straight to the display encode,
and anything above 1 clips. It is the default because every scene in this project was graded against it, so a
curve switched on for all of them would restyle work nobody asked to have restyled.

`'agx'` is AgX — the operator Blender ships as its default view transform, in the polynomial fit three.js calls
`AgXToneMapping`. Two things change. Values above 1 roll off instead of clipping, so a highlight keeps its shape
past the top of the range rather than becoming a flat white shape. And a bright saturated colour desaturates
towards white on the way up, instead of clipping one channel at a time and sliding into a pure primary — that
path through the colour cube is what the *inset* matrix in the middle of it buys. The cost is mid-tone contrast:
a linear 0.18 grey comes out around sRGB 128 under AgX against 118 under the identity, and the whole frame reads
a little flatter and a little cooler in the shadows.

It is a fit and not Blender's own curve, and the two part company by more than the word "fit" suggests. Measured
against the curve Blender applies — a 2048-step ramp from 2^-16 to 2^4 through the AgX view transform at 16 bits
— the polynomial runs *low* through the toe and *high* from the pivot up, by as much as 14.3 sRGB levels and 5.1
on average. A scene lit like daylight spends little time in that band; a night scene spends all of it there, and
the shape reads as crushed dark objects against lifted mid-tones.

`'agx-blender'` is the same transform carrying Blender's own contrast curve instead: the sigmoid the AgX config
is generated from, two hyperbolic segments meeting at a pivot, with its five parameters recovered by rendering
that ramp through Blender and fitting what came back rather than copied out of a config. Everything around the
curve is shared, so this is only about where a value lands. Over the same ramp it is 0.3 sRGB levels from
Blender on average and 0.8 at worst. Reach for it when the frame is meant to match an EEVEE render; `'agx'` is
still what to reach for when you want the filmic answer and were grading against it. It is the more expensive of
the two — two `pow`s a channel against a polynomial's six multiplies — and it is a separate mode precisely so
that nothing already graded against the fit moves.

**The sRGB encode is not this.** It happens at the attachment, after the curve, on both settings — so a post body
still returns linear whichever mode is selected, and a screenshot is sRGB either way.

The clear colour goes through it too: `scene.background` is written into the image the chain reads, so a
background lands where a Blender world of the same colour lands rather than beside it.

Changing it retires one pipeline and compiles another, which makes it a setting rather than something to animate
— `three.toneMappingExposure` is the knob that costs nothing. Like the post chain it belongs to the renderer and
not to the scene, so `new three.Scene()` does not reset it. Needs a GPU device.

```js
three.toneMapping = 'agx';
three.toneMappingExposure = 1;
```

## three.toneMappingExposure

What the frame is multiplied by before the curve, 1 by default. A stop of exposure in the photographic sense: 2
is one stop up, 0.5 one stop down. Wants a finite number of 0 or more.

**Only `'agx'` reads it.** Under `'none'` there is no curve for it to be the exposure of, and a multiply followed
by a clip is not one. The value is kept across a change of mode either way, so setting it before switching the
curve on works.

It is a uniform on the tonemap rather than part of its shader, so writing it is a four-byte push that takes
effect on the next frame with no compile. That is what makes it the half of this pair that can be animated —
a fade to white is this, a change of curve is not.

## three.depthPrepass

Draw the opaque and cut-out geometry depth-only before the scene pass, so each pixel is shaded once instead of
once per layer of overdraw. `true` by default at a desk, and `false` on a Quest.

On a Quest the GPU sorts out overdraw itself. It bins the frame into tiles and keeps a coarse depth of the
whole frame (LRZ) before shading any of it, so hidden fragments are thrown away early without a prepass. There
the prepass mostly doubles the vertex work, which is the headset's dearest: on `examples/vr_bench.js`, a
400k-triangle scene took 8.5 ms without it and 15 ms with it, and four overlapping layers of wall cost less
without it too. That holds for materials with no alpha test. A material with an `alphaTest`, or a `fragment:`
body that discards, has to decide whether each fragment exists before its depth can be written, so it loses the
early rejection and its overdraw is shaded; turn the prepass on if a scene is full of those.

It costs a depth-only pass over the same geometry and pays wherever the fragment shader is expensive and things
stand in front of each other — foliage, a crowd, a corridor. A flat scene with no overdraw pays the extra pass
for nothing, which is what turning it off is for. `stats().fragmentsShaded` divided by the pixel count is how to
tell which one you have: near 1 with it on, and whatever the overdraw is with it off.

A material the prepass cannot speak for is drawn exactly as it was before: anything transparent, a debug line, a
`vertex:` body — which moves the surface in a shader the prepass does not run — and a `fragment:` body that
discards, since nothing here can know what shape it cuts. `stats().prepassDraws` is how many draw calls the
prepass made, so a scene where that stays 0 is one it could not help.

Like the post chain it belongs to the renderer rather than to the scene: `new three.Scene()` does not reset it.

```js
three.depthPrepass = false;
```

## three.alwaysRender

Draw every frame, even one that would put back exactly the picture already on screen. `false` by default.

The renderer folds everything a frame uploads — the frame block, the lights, the shadow views, the instance
array, the draw records, the material tables, the poses — into one key, and when the key has not moved since the
last frame it drew, it presents the image it already has instead of drawing it again. The animation callback
still runs; what is skipped is the shadow pass, the depth prepass, the scene pass and the post chain. That is
what keeps a paused game, a menu or an idle editor at the desktop's idle power. `stats().skippedFrames` and
`stats().renderedFrames` are the pair that says how often it happened.

A frame is drawn whenever anything the fold can see has changed: a node moved, a light or the camera moved, a
material colour or a shader uniform was written, a texture was replaced, the window or the render size changed,
or the interface asked for a frame. `three.clock.time` is folded in only when something reads it — a material
body that reads `s.time` or `v.time`, or any `three.setPost()` pass — so a shader that animates off the clock
goes on being drawn every frame, and a scene where nothing samples it does not. A uniform a script writes every
frame is not the clock: it moves the key because the value moved, so a material animated from JavaScript stops
being redrawn the moment the script stops writing it.

Turn this on for a picture that changes through a door the fold cannot see. A headless `--frames` batch and
every screenshot always draw, whatever this is set to: each of those asks for a frame explicitly.

```js
three.alwaysRender = true;
```

## three.sceneCache

Reuse unchanged colour and depth inside a frame that is being drawn. `true` by default.

This is a diagnostic and compatibility switch for the screen-space scene cache. Set it to `false` to force every
submitted frame through the traditional full scene pass, which makes an image or GPU comparison use the same
shaders without rebuilding the engine.

It is independent of `three.alwaysRender`. `alwaysRender` decides whether an unchanged frame is submitted at all;
`sceneCache` decides how many pixels of a submitted frame are rebuilt. With both enabled, every frame is submitted
but a moving object can still redraw only its affected rectangle. `stats().sceneCachePixels` and
`stats().sceneCacheReused` are cumulative rebuilt and preserved pixel counts.

```js
three.sceneCache = false;
```

## three.platform

Read-only snapshot of the host OS, active render profile, and GPU capabilities so games can adapt defaults across desktop, PCVR, and Quest without guessing:

```js
const { os, profile, gpu, tiler, multiview, msaa, foveationSupported } = three.platform;
```

## three.tuning

Live-safe render tuning knobs using the same names as CLI `--tune` and Android `debug.three.*` properties:

- `three.tuning.profile` — read-only active preset (`'desktop'`, `'pcvr'`, or `'quest'`).
- `three.tuning.shadowFilter` — `'4tap'` (receiver-plane 4-tap PCF) or `'1tap'` (1-tap hardware 2x2 PCF).
- `three.tuning.directEyes` — `'auto'`, `'always'`, or `'never'` (controls whether multiview XR writes straight into eye swapchain images).
- `three.tuning.depthPrepass` — alias for `three.depthPrepass`.
- `three.tuning.sceneCache` — alias for `three.sceneCache`.

```js
three.tuning.shadowFilter = three.platform.tiler ? '1tap' : '4tap';
```

## the handle three.setPost() and three.addPass() answer with

`{ fragment, index, uniforms, textures }` — the body that is running, where in the chain it runs, and live
uniforms and textures objects exactly like a material's.

`post.uniforms.gain = 2` is a 4-byte write that takes effect on the next frame with no compile and no pipeline,
which is what makes an animated post pass free, and `post.textures.grade_lut = other` swaps an image the same way.

Only names given at the call exist; assigning any other throws. A later `setPost` replaces the whole chain, and
writing through a handle from before it throws rather than steering whatever is at that index now. `addPass`
leaves earlier handles working.

# The interface and debug output

## three.debug.write(...values)

How a script answers with a value. Every argument becomes one entry in the `debug` array of the result, as JSON
rather than as text inside the log — so an object stays an object instead of arriving escaped in a string.

It can be called from wherever the number was worked out rather than gathered into one expression at the last
line, and it works inside a system or an animation callback. On the command line it prints as `debug: [...]`.

Entries written in a frame are held and reported by the next run, the way `console.log` from a callback is. A
value with no JSON form — a cycle, a function, undefined — arrives as the text `String(value)` would have shown
rather than punching a hole in the array.

```js
three.debug.write({ crates: Crate.count, wumpa: Wumpa.count });
```

## three.debug.overlay(text)

One line over the top-left of the frame, and one entry in the run's `debug` array as `{ overlay: "..." }` — so a
person and an agent read the same line, and a screenshot carries it, because the text is drawn into the offscreen
target the same as the scene is.

It lasts one frame: set it again each frame to keep it up, which makes a HUD one line and lets a
one-shot note clear itself.

```js
three.frame(() => three.debug.overlay(`hp ${p.hp}`));
```

Text only, no layout and no widgets, so nothing here can swallow a click.

## three.ui.set(tree)

The interface, as one description: a tree of plain objects, each with a `type`.

- Layout — `column`, `row`, `stack`, `padding`, `grid`, `clip`, `anchored`, `scroll`.
- Painted — `rect`, `label`, `draw`.
- Interactive — `button`, `checkbox`, `slider`, `select`, `tree`, `textfield`, `menu`, `dialog`, `confirmDialog`,
  `fileBrowser`, `contextMenu`.
- Node editor — `nodeGraph`, with `nodeCard` and `portRow` inside it.

Children go in `children: [...]` or `child: {...}`, and a falsy child is skipped, so `cond && {...}` is how a row
is conditional.

Colours take a hex number, an `[r, g, b]` or an `[r, g, b, a]`; `radius` and insets take one number, two, or four
in cui's order — insets `{left, top, right, bottom}` and radius `{TL, TR, BR, BL}`. `size` is per axis and 0 means
take what you are offered.

Handlers are `onClick`, `onChange`, `onCommit`, `onSubmit`, `onSelect`, `onToggle`, `onHover`, `onConfirm`,
`onDismiss`, `onChoose` and `onPointer`, and they must be synchronous, because a handler runs inside the frame and
the frame does not wait.

It is drawn over the finished frame into the same image a screenshot reads, so an agent sees the interface a
person sees. `three.ui.set(null)` takes it down.

On a headset that is the wrong place for it: one picture at the same pixels in both eyes reads as infinitely far
away. `new three.UiPanel(...)` takes the same tree, `patch` and widgets and draws them on a quad in the scene —
see UiPanel in `classes.md`.

Call this when the shape changed and `three.ui.patch` when a value did: the tree is retained and a node that did
not change costs nothing to redraw, so rebuilding it every frame is the one thing worth not doing.

The other door is `three.Widget`, which does that bookkeeping for you: `render()` describes the interface as it is
now and what reaches the host is the difference. The two are exclusive — this verb throws while a widget is
mounted — because the last one through would win every frame.

## menu

A menu bar: one or more top-level titles, each opening a dropdown when clicked.

- `menus` — `[{ title, items }]` (`title` also takes `label`). Default `[]`.
  - An item is a string (its label), `'-'` or nothing (a divider), or `{ label, shortcut, checked, disabled }`.

`onSelect(menu, item)` fires when an entry is picked — the index of the title on the bar, then the index of the
entry beneath it, both from zero. `item` counts every row of the dropdown in order, dividers included, because
that is the order cui built them in.

`three.ui.patch` can replace `menus` wholesale; nothing else about a menu is a value.

```js
three.ui.set({
  type: 'menu',
  key: 'mainMenu',
  menus: [
    { title: 'File', items: [
      'New', 'Open…', '-',
      { label: 'Save As…', shortcut: 'Ctrl+Shift+S' },
      { label: 'Quit', shortcut: 'Ctrl+Q' },
    ] },
  ],
  onSelect: (menu, item) => { if (menu === 0 && item === 3) saveAs(); },
});
```

## confirmDialog

A yes/no question the interface owns: a title, a message and two buttons.

- `message` (or `text`) — the question. Read after the general caption, so `message` wins if both are given.
- `title` — defaults to `''`.
- `confirm` — the confirm button's label. Empty is `'OK'`.
- `decline` — the decline button's label. Empty is `'Cancel'`.
- `open` — rides on `checked`: whether the question is showing. Default `false`.

`onConfirm()` fires for the confirm button, with no arguments. `onDismiss()` fires for every other way out — the
decline button, the close glyph, ESC — also with no arguments, because to a script "no" and "went away" are the
same event.

`open` is the value a snapshot must name: a `three.ui.set` that leaves it out is a question that defaults closed,
which is why a HUD toggles it with `three.ui.patch(key, { open })` instead of rebuilding. `text` (the message) is
patchable too, and can be changed while the question is still open.

```js
three.ui.set({
  type: 'confirmDialog', key: 'deleteConfirm', title: 'Delete file',
  message: `Delete ${name}? This cannot be undone.`,
  confirm: 'Delete', decline: 'Keep', open: confirming,
  onConfirm: () => { del(name); confirming = false; },
  onDismiss: () => { confirming = false; },
});
```

## fileBrowser

A directory listing a script can pick a file out of.

- `start` (or `path`) — where it opens. Defaults to the first `--script`'s folder.
- `mask` — rides on `options`: a list of `path::ls`-style patterns (literal text with at most one `*`, e.g.
  `'*.glb'`), any one of which a file must match to be listed. Directories are never filtered. Empty (the default)
  shows everything.

`start` is resolved as `three.load` resolves a path, and a bad start opens at the first script's folder instead of
failing. The browser can walk anywhere on disk. The paths it hands back are the ones it lists — absolute when it
opened at the folder — which is a path form `three.load` accepts. A run with no script opens where three was started.

`onChoose(path)` fires when a row is activated (double-click, Enter) — the string path. `onSelect(path)` fires for
a single click, highlighting a row without opening it. `onChange(path)` fires when the listing itself moves to a
new directory, which is what a breadcrumb reads.

`three.ui.patch` can replace `options` (the mask) wholesale — it re-reads the current directory under the new
filter. `start` is not patchable; open somewhere else with `three.ui.set`.

```js
three.ui.set({
  type: 'fileBrowser', key: 'kitPicker',
  start: 'kit/', mask: ['*.glb'],
  onChoose: path => three.load(path),
});
```

## nodeGraph

A node editor: cards on a pannable, zoomable plane, ports on their edges and wires between them. The data is the
script's, by index, and the graph reports what the user did; the script changes its data and renders again, and a
move, a new wire or a selection arrives as a patch rather than a rebuild.

- `nodes` — `{ pos, title, tag, width, header, selected, error, running, muted, progress }` each. `pos` is the
  card's top-left on the plane.
- `ports` — `{ node, output, label, color, square, hollow }` each, `node` an index into `nodes`. Inputs sit on the
  left edge, outputs on the right.
- `wires` — `{ from, to, color, selected }` each, port indices from an output to an input.
- `view` — `{ pan: [x, y], zoom }`: the plane point at the top-left and the zoom. Carried across a rebuild when
  left out, like a scroll offset.
- `children` — one `nodeCard` per node: `{ type: 'nodeCard', node: i, child }`, its child the node's body — any
  widgets. A `{ type: 'portRow', port: p, child }` in a body puts that port level with the row, which is how a
  setting that can also be wired is drawn.
- Colours — `planeColor`, `gridColor`, `cardColor`, `headerColor`, `cardBorder`, `textColor`, `accent` (the
  selection).

The editors on the cards are ordinary widgets drawn through the plane's transform, so they are clicked and typed
into where they are drawn at any zoom. A left drag on a card moves it with everything selected; from an output it
draws a wire, and from a wired input it picks that wire up; on empty space it is a selection box. A right or middle
drag pans and the wheel zooms about the pointer (a trackpad pans, and zooms with Ctrl). Delete, Ctrl+C/X/V/D/A/Z/Y,
Space/Tab and F work while the graph has the keyboard — a click on it gives it — and keys it does nothing with
still reach the script.

Handlers: `onSelect(node, mode)` (node -1 is empty space; mode `'replace'`, `'add'` with Shift, `'toggle'` with
Ctrl), `onBox(nodes, mode)`, `onMove(dx, dy, done)` — plane units, and one last call with `done` that is the move's
single undo step — `canConnect(from, to)` (answered synchronously while a wire is dragged; only acceptable ports
light up), `onConnect(from, to)`, `onDisconnect(wire)`, `onWireSelect(wire, mode)`, `onWireDropped(port, plane,
screen)`, `onContext(target, index, plane, screen)` (`'background'`, `'node'`, `'port'` or `'wire'`),
`onCommand(name)` (`'delete'`, `'copy'`, `'cut'`, `'paste'`, `'duplicate'`, `'selectAll'`, `'undo'`, `'redo'`),
`onAddRequest(plane, screen)` (double-click on empty space, or Space) and `onView(pan, zoom)`. `screen` points are
the interface's own coordinates — where a `contextMenu` opens.

`three.ui.patch` can write `nodes`, `ports`, `wires` (each replaced wholesale, the others kept) and `view`.

```js
three.ui.set({ type: 'nodeGraph', key: 'graph', nodes, ports, wires,
  onMove: (dx, dy) => { for (const n of selected) { n.pos[0] += dx; n.pos[1] += dy; } redraw(); },
  onConnect: (from, to) => { wires.push({ from, to }); redraw(); },
  children: nodes.map((n, i) => ({ type: 'nodeCard', node: i, child: bodyOf(n) })),
});
```

## contextMenu

A menu that opens at a point: the right-click menu, and a node editor's "add a node" search.

- `items` — strings, or `{ label, category, hint, disabled }`. Consecutive items with the same `category` are
  grouped under it.
- `open`, `at` — whether it is open and its top-left on screen; it is kept on screen. A patch of `open` (with `at`)
  opens it without a rebuild.
- `searchable` — a field at the top that takes the keyboard and narrows the list by label or category;
  `placeholder` is its prompt.
- `width`, `maxHeight` — taller lists scroll.

Up and Down move the highlight, Return chooses, Esc and a click outside dismiss. `onChoose(index)` and
`onDismiss()`. Put it after what it serves, so it paints over it.

## dialog

A floating titled panel holding whatever tree you like — the one interactive kind whose body survives being
closed.

- `title` (or `text` or `label`) — defaults to `''`.
- `open` — rides on `checked`: whether the panel is showing. Default `false`.
- `modal` — dims and blocks the rest of the interface while open.
- `closeOutside` — a press on that dim also dismisses.
- `scrim` — the dim's colour. Rides on `pressColor`, since a dialog has no pressed state of its own to spend that
  field on.
- `children` / `child` — the body. Layout fields (`gap`, `size`, `main`, `cross`, …) describe this body, not the
  panel chrome, which cui sizes itself.

`onDismiss()` fires with no arguments for the close glyph, ESC, or a press on a close-outside backdrop. It does
**not** fire for a script's own `three.ui.patch(key, { open: false })` — a script that just closed its own panel
does not need telling.

Closing does not rebuild the body: a `dialog`'s children are an element the host keeps and cui borrows rather than
a list rebuilt from the snapshot, so text typed into a field, a scroll offset, a dragged position are exactly where
they were left when it opens again. `open` is the value a snapshot must name, for the reason a confirmation's is.
`three.ui.patch` can change `open` and `text` (the title — renaming it while open costs the keyboard focus anything
in the body was holding, since the panel rebuilds); nothing else here is a value.

**Put a dialog in a `stack`.** cui places the panel against where the node was last drawn, so a node its parent
moves — the second child of a column, say — puts the panel that far wrong and never corrects it. A stack's
children all share one origin, and a modal wants that for a second reason: it fills what it is offered, so in a
column it would claim a row the column's whole height.

```js
three.ui.set({
  type: 'stack',
  children: [
    { type: 'rect', size: [960, 540], color: 0x101010 },
    {
      type: 'dialog', key: 'saveAs', title: 'Save As', open: showSaveAs,
      modal: true, closeOutside: true, size: [320, 0],
      children: [{ type: 'column', gap: 8, children: [
        { type: 'textfield', key: 'saveName', text: name, onChange: t => name = t },
        { type: 'row', gap: 8, children: [
          { type: 'button', text: 'Cancel', onClick: () => showSaveAs = false },
          { type: 'button', text: 'Save', onClick: () => save(name) },
        ] },
      ] }],
      onDismiss: () => { showSaveAs = false; },
    },
  ],
});
```

## three.ui.patch(key, props)

One keyed node, one or more of its values — the verb a HUD uses.

```js
three.frame(() => three.ui.patch('fps', { text: `${fps | 0} fps` }));
```

A node carries a `key` in the snapshot that named it, and the key lives until the next `three.ui.set`. Patching
one that names nothing throws rather than doing nothing, because a HUD that silently froze is the failure that
costs an afternoon.

The fields are the ones that are values rather than structure: `text`, `value`, `checked`, `open`, `selected`,
`offset`, `disabled`, `color`, `min`, `max`, `size`, plus `ops`, `options`, `rows` and `menus`, which replace a list
wholesale. Anything that would change the shape of the tree is a `set`.

## three.ui.draw(ops)

The screen-space layer: a list of drawings positioned in frame pixels. A crosshair, a health bar, a damage flash
and a minimap are all this, and none of them is a widget.

Seven ops, which are the whole drawing surface the built-in widgets paint with:

- `rect` `{at, size, color, radius, borderColor, borderWidth}`
- `circle` `{center, radius, color}`
- `ellipse` `{center, radii}`
- `line` `{from, to, thickness, color}`
- `arc` `{center, radius, start, sweep, thickness, color}` — radians, 0 at +x, turning clockwise
- `text` `{at, text, size, color}`
- `shadow` `{at, size, blur, color, radius}`

Coordinates are the same top-left image pixels `three.input.pointer` arrives in, so a reticle at the cursor needs
no conversion.

It is a `three.ui.set` — one draw node filling the frame — so it replaces the interface. To put drawings beside
widgets, use `{ type: 'draw', size, ops }` inside the tree, where the coordinates are then the node's own and
`onClick` makes it clickable.

## three.ui.icon(name, svg, options)

Adds an icon a `tree` row can name, and answers its number. `svg` is drawn on an 18-unit viewBox centred on its
origin and tinted `options.color`; `currentColor` strokes and fills take the tint. `options.off` is the SVG a
switch draws while it is off — an open eye and a shut one — in `options.dim`; without it the same SVG is drawn
dimmer.

```js
three.ui.icon('crate', '<svg xmlns="http://www.w3.org/2000/svg" viewBox="-9 -9 18 18" ...>', { color: 0xf0a040 });
new Tree([{ label: 'box_1', icon: 'crate' }]);
```

The host seeds eight, numbered 1 to 8: `scene`, `model`, `mesh`, `skeleton`, `light`, `camera`, `eye` (its shut form
is the `off` drawing) and `eye_shut`. A row may name an icon or give its number, and a name nothing knows throws
naming it. The table holds 256; a tree built before an icon was added does not know it until its next build.

## three.ui.measure(text, options)

What a string will take, as `[width, height]` in pixels. `options` is `{ font, size }`.

Drawing text by hand is arithmetic without it — centring a readout inside an arc is a measured width — and this is
the same measurement the renderer makes when it lays the glyphs down, so positioning by it lands where they go.

## three.ui.slot

Where a native plugin has offered to let a script draw, if one has:
`{ present, generation, x, y, width, height }`.

A host loaded with `--plugin` can name an element of its **own** interface as the place a snapshot goes. With one
offered, `three.ui.set` lands in that pane and the application around it stays on screen; without one — no plugin,
or a plugin that has offered nothing — `present` is false and `set` behaves as it always has, taking the frame.

The snapshot does not survive the slot. The pane can be closed or its tab switched, and what was in it is
recycled, so a panel written against an editor watches the generation and draws itself again:

```js
let seen = -1;
three.systems.frame('panel', () => {
  const slot = three.ui.slot;
  if (!slot.present) return;
  if (slot.generation !== seen) { seen = slot.generation; three.ui.set(panel(slot)); }
  three.ui.patch('count', { text: `${n}` });
});
```

`width` and `height` are the pane's, in the same points every other number here is in, and are zero for the one
frame between the plugin offering the slot and the interface laying it out.

`x` and `y` are the pane's top-left corner in window points. They are there for one job: `three.input.pointer` is
the **window's** and knows nothing about panes, so a panel that draws its own controls with `three.ui.draw`
subtracts them to hit-test.

```js
const p = three.input.pointer;
const local = { x: p.x - slot.x, y: p.y - slot.y };
```

Widgets in a snapshot never need this — the interface lays them out and hit-tests them. The pointer reading is
global, so it is true through a menu the host has painted over the pane; a `draw` node does not own the pointer
yet.

## three.ui.scale

How big the whole interface is drawn. 1 is the size every other number in this section is written against, and
1.25 makes everything a quarter bigger.

```js
three.ui.scale = 1.25;
```

It scales the coordinate space rather than a font: the tree is laid out in a space that much smaller and stretched
back over the frame, so the chrome a script cannot put a number on — a menu bar's height, a dialog's title, a file
browser's rows — grows with the panels around it. Glyphs are rasterised at the frame's own density, so text comes
out bigger rather than blurrier.

Reading it answers the scale in force. A value that is not positive throws, and anything outside 0.25 to 4 is
clamped to it.

The one thing it moves: `three.ui.draw` and a `draw` node's coordinates are the interface's, and
`three.input.pointer` is the window's. At a scale other than 1 a drawing placed at the cursor divides.

```js
const p = three.input.pointer, s = three.ui.scale;
three.ui.draw([{ op: 'circle', center: [p.x / s, p.y / s], radius: 8, color: 0xffffff }]);
```

## three.ui.clear()

Takes the interface down, mounted widgets included.

`three.debug.overlay` is not part of it and stays: the debug line and a script's interface are two floors of one
root, with the line always on top.

## three.ui.flush()

Re-render every `three.Widget` whose state has changed, now, instead of when the frame reaches the `ui.widgets`
system.

A script only needs it to look at an interface without drawing a frame first — a test, or a screenshot taken
straight after a mutation.

## three.debug

What the renderer draws instead of the scene, when you ask. `three.debug.view` is `'off'` (the default),
`'shadow'`, `'shadowMap'` or `'features'`.

It exists because a frame with no visible shadows has three explanations — the pass did not run, the pass ran and
the map is fitted somewhere else, or everything in shot is genuinely inside one big shadow — and until this
existed the renderer distinguished none of them.

- `'shadow'` draws how much light reaches each surface as greyscale: white is lit, black is fully shadowed.
  Uniformly white is a pass that did not run or a fit nothing landed in; uniformly dark usually means the sun is
  low enough that a wall is shadowing the whole scene.
- `'shadowMap'` draws the depth the lookup reads at each surface, near-to-far greyscale — the map itself, seen
  through the geometry that samples it. Magenta is outside the fitted box, so a mostly-magenta frame is a
  `three.light.shadow.distance` fitted somewhere other than where you are looking; dark purple is no shadow pass
  this frame.
- `'features'` draws which features the shader drawing each surface kept. A frame decides them: with no
  area light, spot, local shadow, second directional, baked light, environment map, light map, occlusion, sun
  shadow or light besides the sun, the renderer draws with a shader that leaves that code out, which a mobile GPU runs much faster. They
  are stripes along world x, two metres wide and in that order: grey where kept, black where left out.

The sky is not a surface and has no shadow, so a debug view colours only what the geometry covers.

It is deliberately not scene state: `new three.Scene()` does not clear it, for the same reason it does not move
the camera. Pair it with `three.light.shadow.fit` for the numbers, and with `--frames` if you are running
headless.

## three.compute

GPU work that is not a picture: buffers a script owns, kernels compiled from shader source, and the
dispatches between them. Nothing here needs a scene, a camera or a frame — it is the device, and it
is why an inference step or a solver can be written in a script.

```js
const n = 4096;
const a = three.compute.f32(n);
const result = three.compute.f32(n);

for (let i = 0; i < n; i++) a.bytes[i] = i;
a.write(a.bytes);                       // one upload for the whole fill

const kernel = three.compute.kernel(`
float a[];
float result[];

struct Push @pushconstant
{
    float scale;
    uint  n;
}
Push push;

struct ComputeIn { uint3 thread @builtin(global_invocation_id); }

fn void main(ComputeIn input) @compute @threads(64, 1, 1)
{
    uint i = input.thread.x;
    if (i >= push.n) return;
    result[i] = a[i] * push.scale;
}
`, { name: 'scale' });

kernel.run({ a, result }, { threads: n, push: { scale: 2, n: three.compute.uint(n) } });
result.read();
console.log(result.f32(5));
```

### The two directions are explicit

`write()` uploads and `read()` downloads, and `buffer(code, count, data)` does both at creation.
Changing `buffer.bytes` changes the *host* copy; nothing reaches the GPU until `write()` submits it.
That is not an oversight — a buffer is read by a kernel and not by JavaScript, and an implicit upload
per element would be one submission per element for a fill a script meant as one.

```js
const weights = three.compute.f32(count, values);   // created and uploaded
weights.write(moreValues);                          // uploaded again
weights.read();                                     // downloaded into .bytes
```

### three.compute.f32(count, data?), u32, bytes

A buffer of `count` elements. `'f32'` and `'u32'` are four bytes each, `'bytes'` is untyped — a pool,
a packed block, whatever the shader says the bytes mean. The full list of element types is on
`three.compute.buffer`.

`data` is optional and becomes the buffer's first contents: a plain array of numbers for the typed
kinds, bytes for `'bytes'`. Without it the buffer holds zeroes, which is what an output or a scratch
buffer wants.

```js
const input = three.compute.f32(1024, values);
const output = three.compute.f32(1024);
const scratch = three.compute.bytes(4096);
```

### buffer.bytes, buffer.f32(i), buffer.dispose()

`.bytes` is the live typed view — a `Float32Array` for an `'f32'` buffer, a `Uint8Array` for
`'bytes'` — and `f32(i)`, `u32(i)`, `i32(i)`, `u8(i)` read one element of the host copy. `f32(0)` is
a byte read where `f32()[0]` builds a view per call.

`dispose()` frees the buffer. A handle kept past it is refused by name rather than reaching whatever
was made in its place, and everything a run leaves behind is freed when the run ends.

The host copy behind `.bytes` is made the first time it is used, so a weights buffer the script never
reads costs nothing in the JS heap.

### buffer.write(data, byteOffset?), buffer.readBytes(byteOffset?, byteCount?)

`write` with an offset replaces that range and leaves the rest alone. `readBytes` downloads a range
into a new `Uint8Array` without touching `.bytes`, which is how to check one row of a buffer too big
to want whole. Both submit what was recorded first, so they see the work before them.

### buffer.view(byteOffset, byteSize?)

A range of a buffer, bound where a whole one would go: a KV cache's layer, one half of a packed pair.
The offset must be a multiple of `three.compute.limits.bindingAlignment`, and a size left out runs to
the end of the buffer.

```js
attention.dispatch({ q, k: cache.view(layer * layerBytes, layerBytes), out }, { threads: n });
```

### three.compute.kernel(source, options)

One kernel: from a shader source, or from a module that is already SPIR-V.

A **string** is a complete program in the engine's own shader language: its `@storage` buffers —
which are the names `run` binds by — its `@pushconstant` block, and a `@compute` entry point with
`@threads`. A source that does not compile throws with the compiler's line, column and caret,
prefixed by the kernel's name.

**Bytes** — a `Uint8Array` or `ArrayBuffer` — are a compiled module, dispatched as it is:

```js
const kernel = three.compute.kernel(three.compute.spirv('shaders/batched_matmul_q8.spv'), {
	entry: 'batched_matmul_q8',
});
```

That is the shape a shipped pipeline kernel has, and the module is read rather than trusted: its
bindings, its push block's size and its workgroup size all come out of the module's own declarations.

- `name` — what a diagnostic blames. `'kernel'` when it is not given.
- `entry` — which entry point to build the pipeline for. `'main'` when it is not given, which a module
  from another compiler rarely uses — `-fvk-use-entrypoint-name` names each entry after its function.
  In a module of many entries (SPIR-V 1.4 or later), the kernel is
  described by that entry alone: its own buffers, its own push block and its own `@threads`.
- `pushFields` — the push block's field names in the shader's own order, for `run({ push: {...} })`.
  Read from the module when it is not given.

### three.compute.adopt(handle, type?, count?)

A buffer the host program made, wrapped for binding: an embedding program that streams a model's weights
onto the GPU itself hands the script a handle (`JsRuntime.adopt_storage_buffer` on the C3 side), and this
makes it a `ComputeBuffer` like any other. `type` and `count` say how `.bytes` should read it — `'bytes'`
and its byte length when left out. The runtime owns the buffer from then on.

### three.compute.spirv(path)

A compiled module read from disk, as bytes the script owns: `kernel(spirv(path), ...)`. The path is
resolved like every other file in the project, so a module shipped next to the binary is
`three.compute.spirv('shaders/zimage.spv')`. A file that is not a SPIR-V module is refused by name.
One module can be read once and used for several kernels.

`kernel.threads` is the entry point's workgroup size, `[x, y, z]` — the module's own `LocalSize`, so a
script can split work-item counts itself or report what a dispatch cost.

### kernel.run(buffers, options), kernel.dispatch(...), three.compute.submit()

`run` records a dispatch, submits it and waits. `dispatch` records without waiting, and
`three.compute.submit()` runs everything recorded since the last submission — one round trip for a
chain of kernels instead of one per step.

`buffers` is either an object named by the shader's own bindings or an array in declaration order:

```js
kernel.run({ a, result }, { threads: n });     // named
kernel.run([a, result], { threads: n });       // positional
```

Named bindings are matched to the shader's own names whatever order the keys are written in. An
object whose keys are not all the shader's names binds in key order instead, which is what a module
with no names needs. A binding is a buffer, a `three.compute.image()`, or — for a `Sampler2D` the
kernel samples — any texture; handing one kind where the shader declares another is refused naming
the binding. `kernel.bindings` lists them as `[{ name, kind, format }]`, `kind` being `'buffer'`,
`'image'` or `'texture'`.

The options:

- `threads` — a work-item count, split by the entry point's own `@threads`. `threads: n`.
- `workgroups` — group counts themselves, for a dispatch about groups rather than about items.
  `workgroups: [32, 8]`.
- `push` — the push block's fields as an object, in the shader's own order. A number is packed as a
  float, which is what a shader reads by default; `three.compute.uint(n)` packs an integer for a
  `uint` field. Raw bytes work too, for a block a script built itself.
- `independent` — `true` leaves out the barrier after this dispatch: the next command does not read
  what this one writes, so the GPU may overlap them. `three.compute.barrier()`, or any later command
  without the flag, is the barrier that covers them.

### three.compute.copy(source, destination, options?), fill, zero, barrier

GPU-side commands recorded in order with the dispatches. `copy` takes `{ srcOffset, dstOffset, size,
independent }` in bytes and copies as much as both sides hold when `size` is left out. `fill(buffer,
word, { offset, size })` writes one repeated 32-bit word in whole-word ranges, and `zero(buffer)` is
`fill(buffer, 0)`.

```js
three.compute.copy(latent, saved);        // before the conditional pass
three.compute.copy(saved, latent);        // back before the unconditional one
three.compute.zero(accumulator);
```

### three.compute.image({ width, height, format, filter, data })

An image a kernel writes and anything else may read: a material's `map`, a post pass's `textures`,
another kernel's input. It is a texture — it goes wherever a texture goes — that a kernel can also
store into, declared in the shader as `image2d<format>`.

```js
const paint = three.compute.image({ width: 256, height: 256, format: 'rgba8' });
const fill = three.compute.kernel(`
image2d<rgba8> target;
struct ComputeIn { uint3 id @builtin(global_invocation_id); }
fn void main(ComputeIn at) @compute @threads(8, 8, 1)
{
    int2 px = int2(at.id.xy);
    if (px.x >= target.size().x || px.y >= target.size().y) return;
    target[px] = float4(float(px.x) / 256.0, float(px.y) / 256.0, 0.5, 1.0);
}`, { name: 'fill' });
fill.run({ target: paint }, { threads: [256, 256] });

scene.add(new three.Mesh(new three.PlaneGeometry(2, 2), new three.MeshLambertMaterial({ map: paint })));
```

- `format` — a storage format as the shader spells it: `'rgba16f'` (the default), `'rgba8'`,
  `'rgba32f'`, `'r32f'`, `'r32ui'`, `'r32i'`, and the extended ones `three.compute.limits.storageImageFormats`
  lists for this device (`'rg16f'`, `'r11f_g11f_b10f'`, `'r8'`, ...). There is no `rgb8` and no sRGB
  storage format: write `rgba8` and encode in the shader if you need to.
- `filter` — how a material samples it, `three.LinearFilter` or `three.NearestFilter`. A format the
  device cannot filter is nearest whatever this says.
- `data` — first contents, in `read()`'s layout. Without it the image starts at zero, which is what
  an accumulator or a histogram wants.

The image's texels are linear values — no sRGB decode on the way into a material. A kernel's write
reaches the next frame without anything else changing: the frame knows a kernel touched an image
and redraws.

An integer image (`r32ui`, `r32i`, ...) is a kernel's and a readback's only: as a material's `map`
it is refused, because a sampler would read its integers as floats. `r32ui` is the one format
`InterlockedAdd(img[px], 1u)` works on.

### image.read(into?), image.write(data), image.dispose()

`read()` copies the texels back as numbers, `width * height * components` of them row by row from
the top, in the typed array the format reads as: a `Float32Array` for every float format (`rgba16f`
included — halves arrive as floats), a `Uint8Array` for `rgba8`, a `Uint32Array` for `r32ui`. `into`
is the array to fill, for a caller doing it repeatedly. `write(data)` replaces every texel from the
same layout, so a readback written back is the image it came from.

`dispose()` gives the image back once whatever the kernels have recorded has run. A material still
drawing with it keeps it.

### three.compute.limits

What this device lets a kernel do: `{ device, cooperativeMatrix, subgroupSize, maxSharedMemory,
maxWorkgroupInvocations, maxBindingRange, maxAllocation, bindingAlignment, maxPushConstants,
maxBindings, storageImageFormats, storageImageReadWithoutFormat, storageImageWriteWithoutFormat,
maxStorageImages, maxImageSize }`. It is for choosing between kernel variants, such as a
cooperative-matrix matmul or a tiled one. `storageImageFormats` is every format this device can
make a `three.compute.image` in; `maxStorageImages` is how many one kernel may declare (four is all
the spec promises); the two `WithoutFormat` flags say whether an `image2d<float4>` — whose format the
host picks — can be read and written.

Kernels compiled from source are cached on disk in the shader cache, keyed by name and source, so a
warm start reads them rather than compiling them again.

### What is not here

No indirect dispatch, no mip levels or image arrays, no atomics beyond what the shader language
already has, and no frame integration: a `submit` is a device round trip the script asks for, not
something the loop does. A post pass that wants a compute shader inside the frame is
`three.addPass({ compute })` instead. The boundary is also the safety valve — a command buffer that runs past the driver's watchdog
timeout is a lost device, and only the caller knows where the work can be cut.
