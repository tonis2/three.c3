<*
 Per-copy animated material overrides driven by `KHR_animation_pointer`.

 Mirrors `scene/morph.c3`: almost no node in a level has an animated material,
 so the active overrides sit in a compact side table on `Scene` rather than on
 every `Node`. `MeshPass.write_material_anims` uploads them once per frame into
 a growable GPU buffer pointed at by `FrameBlock.material_anims`, and each
 animated copy carries `Node.mat_anim` (index + 1) into `Instance.mat_anim` so
 multiple copies animating at different phases stay in a single instanced draw.
*>
module three;

import std::collections::list;

<*
 One node's active animated material state.

 Only the properties indicated by `flags` (`MAT_ANIM_*`) override the bucket's
 `DrawRecord`; non-animated properties keep the material's own values.
*>
struct NodeMaterialAnim
{
	NodeId node;
	uint flags; // MAT_ANIM_* bitmask
	float[2] uv_scale;
	float[2] uv_offset;
	float uv_rotation;
	float[4] base_color; // linear RGBA
	float[3] emissive_factor; // linear RGB
	float emissive_strength;
	float roughness;
	float metallic;
}

<*
 Look up this node's active animated material state, if any.

 @param id : "Node to query"
 @return? NOT_FOUND
*>
fn NodeMaterialAnim? Scene.material_anim(&self, NodeId id)
{
	foreach (&entry : self.material_anims)
	{
		if (entry.node == id) return *entry;
	}
	return NOT_FOUND~;
}

<*
 Store or update a node's animated material override.

 Setting `flags == 0` removes the node from the table and clears `Node.mat_anim`
 so the shader skips the override path completely.

 @param id : "Target mesh node"
 @param state : "Override values and `MAT_ANIM_*` bitmask"
 @return "False when the node is no longer alive"
*>
fn bool Scene.set_material_anim(&self, NodeId id, NodeMaterialAnim state)
{
	if (self.node(id) == null) return false;
	if (state.flags == 0)
	{
		self.clear_material_anim(id);
		return true;
	}

	state.node = id;
	foreach (&entry : self.material_anims)
	{
		if (entry.node == id)
		{
			*entry = state;
			return true;
		}
	}

	self.material_anims.push(state);
	return true;
}

<*
 Remove a node from the animated material table and reset `Node.mat_anim` to 0.

 @param id : "Target mesh node"
 @return "True when an active override was removed"
*>
fn bool Scene.clear_material_anim(&self, NodeId id)
{
	foreach (i, &entry : self.material_anims)
	{
		if (entry.node != id) continue;
		self.material_anims.remove_at(i);

		Node* node = self.node(id);
		if (node != null) node.mat_anim = 0;
		return true;
	}
	return false;
}

<*
 Drop every material override whose node is no longer alive.
*>
fn void Scene.sweep_material_anims(&self)
{
	for (sz i = self.material_anims.len(); i > 0; i--)
	{
		if (self.node(self.material_anims[i - 1].node) != null) continue;
		self.material_anims.remove_at(i - 1);
	}
}
