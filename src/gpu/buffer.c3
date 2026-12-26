<*
 Buffer allocation and upload.

 Geometry reaches the shader through buffer device addresses rather than vertex
 input state. A geometry stream is therefore just a buffer plus a pointer, and
 creating a pipeline from JS needs no vertex-format description at all — the
 whole three.js `BufferGeometry` attribute-binding layer never has to exist.

 Indices are the exception and stay ordinary: `vkCmdBindIndexBuffer` is
 independent of vertex bindings, so `SV_VertexID` arrives already resolved
 through the index buffer and the shader indexes the streams with it directly.
*>
module three;

import vk;

<*
 Uploads a vertex stream and returns its device address.

 Device-local: `vk::new_buffer` sees DEVICE_LOCAL with data attached, adds
 TRANSFER_DST and stages the copy through a host-visible buffer itself.

 @param data : `Tightly packed, exactly as the source file stored it — the shader reads float3 and float2 under scalar layout, so nothing is repacked anywhere.`
 @require data != null && size > 0
*>
fn vk::Memory? Gpu.upload_stream(&self, void* data, sz size)
{
	return vk::new_buffer(
		&self.allocator,
		usage: BUFFER_USAGE_STORAGE_BUFFER_BIT | BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT,
		properties: MEMORY_PROPERTY_DEVICE_LOCAL_BIT,
		data: data,
		data_size: size,
	);
}

<*
 Uploads an index buffer. Also carries storage/BDA bits so compute cluster culling
 can read the cluster-ordered index stream without duplicating memory.

 @require data != null && size > 0
*>
fn vk::Memory? Gpu.upload_indices(&self, void* data, sz size)
{
	return vk::new_buffer(
		&self.allocator,
		usage: BUFFER_USAGE_INDEX_BUFFER_BIT | BUFFER_USAGE_STORAGE_BUFFER_BIT
			| BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT,
		properties: MEMORY_PROPERTY_DEVICE_LOCAL_BIT,
		data: data,
		data_size: size,
	);
}

<*
 Whether the device has a host-visible memory type that is also cached.

 `create_dynamic` asks for one when it exists. The property set is a request, not
 a preference: the allocator answers the first type carrying every bit asked for,
 and on a device without a cached host-visible type that answer would be a type
 with no `HOST_VISIBLE` at all rather than a slower one.
*>
fn bool Gpu.has_cached_dynamic_memory(&self)
{
	return self.has_memory(
		MEMORY_PROPERTY_HOST_VISIBLE_BIT | MEMORY_PROPERTY_HOST_COHERENT_BIT | MEMORY_PROPERTY_HOST_CACHED_BIT,
		uint::max
	);
}

<*
 A buffer the CPU rewrites every frame and the shader reads by address — the
 per-frame instance array and the frame block.

 Host-visible rather than device-local with a staging copy, the opposite of
 `upload_stream` and for the opposite reason: the contents change every frame,
 so staging would cost a copy command and a barrier per frame to save a read
 that happens once per vertex. Coherent, so there is nothing to flush and
 `Memory.upload` is a memcpy into the mapped page.

 **Cached, when the device offers it**, because the CPU reads these pages back:
 `MeshPass.fold_frame_key` folds the whole instance array into the picture key
 every frame, and an uncached mapping of the same bytes runs that hash at a
 fortieth of the speed — measured at 10.4 ms of a 12.9 ms frame on a
 4,586-instance scene. The GPU reads these buffers either way, so the fallback
 only gives up the host's read bandwidth.

 Allocate one per frame in flight, never one shared. The GPU may still be
 reading last frame's instance array, so writing a slot is only safe after that
 slot's fence has been waited on — which is what `Renderer.frame` and
 `Renderer.capture` do before they record.

 @require size > 0
*>
fn vk::Memory? Gpu.create_dynamic(&self, sz size)
{
	vk::MemoryPropertyFlags properties = MEMORY_PROPERTY_HOST_VISIBLE_BIT | MEMORY_PROPERTY_HOST_COHERENT_BIT;
	if (self.has_cached_dynamic_memory()) properties |= MEMORY_PROPERTY_HOST_CACHED_BIT;
	return vk::new_buffer(
		&self.allocator,
		usage: BUFFER_USAGE_STORAGE_BUFFER_BIT | BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT,
		properties: properties,
		data_size: size,
	);
}

<*
 A buffer the GPU both writes and reads, with no host mapping and no upload —
 what compute skinning writes its posed vertices into.

 Unlike `upload_stream` it has no initial contents, since the first thing to
 touch it is a dispatch; unlike `create_dynamic` it is not host-visible, since
 the CPU never reads or writes a byte and a host-visible heap would cost
 bandwidth for a mapping nothing uses.

 Still one per frame in flight where it is used: the GPU may be reading last
 frame's posed vertices while this frame's dispatch wants to overwrite them, and
 a barrier inside one frame says nothing about the frame before it.

 @require size > 0
*>
fn vk::Memory? Gpu.create_device_storage(&self, sz size)
{
	return vk::new_buffer(
		&self.allocator,
		usage: BUFFER_USAGE_STORAGE_BUFFER_BIT | BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT,
		properties: MEMORY_PROPERTY_DEVICE_LOCAL_BIT,
		data_size: size,
	);
}

<*
 Host-visible indirect-draw command buffer readable by `vkCmdDrawIndexedIndirect`
 and atomically updated by GPU compute culling shaders.

 @require size > 0
*>
fn vk::Memory? Gpu.create_indirect_dynamic(&self, sz size)
{
	vk::MemoryPropertyFlags properties = MEMORY_PROPERTY_HOST_VISIBLE_BIT | MEMORY_PROPERTY_HOST_COHERENT_BIT;
	if (self.has_cached_dynamic_memory()) properties |= MEMORY_PROPERTY_HOST_CACHED_BIT;
	return vk::new_buffer(
		&self.allocator,
		usage: BUFFER_USAGE_INDIRECT_BUFFER_BIT | BUFFER_USAGE_STORAGE_BUFFER_BIT
			| BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT | BUFFER_USAGE_TRANSFER_DST_BIT,
		properties: properties,
		data_size: size,
	);
}

<*
 Device-local index buffer written by compute cluster culling and bound with `vkCmdBindIndexBuffer`.

 @require size > 0
*>
fn vk::Memory? Gpu.create_index_storage(&self, sz size)
{
	return vk::new_buffer(
		&self.allocator,
		usage: BUFFER_USAGE_INDEX_BUFFER_BIT | BUFFER_USAGE_STORAGE_BUFFER_BIT
			| BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT,
		properties: MEMORY_PROPERTY_DEVICE_LOCAL_BIT,
		data_size: size,
	);
}
<*
 Host-visible memory one copy to the device reads from, filled from `data` when
 there is any. Freed by the caller once the copy has finished.
*>
fn vk::Memory? Gpu.create_upload(&self, sz size, void* data = null)
{
	return vk::new_buffer(
		&self.allocator,
		usage: BUFFER_USAGE_TRANSFER_SRC_BIT,
		properties: MEMORY_PROPERTY_HOST_VISIBLE_BIT | MEMORY_PROPERTY_HOST_COHERENT_BIT,
		data: data,
		data_size: size,
	);
}

<*
 Host-visible memory one copy from the device lands in.
*>
fn vk::Memory? Gpu.create_readback(&self, sz size)
{
	vk::MemoryPropertyFlags properties = MEMORY_PROPERTY_HOST_VISIBLE_BIT | MEMORY_PROPERTY_HOST_COHERENT_BIT;
	if (self.has_cached_dynamic_memory()) properties |= MEMORY_PROPERTY_HOST_CACHED_BIT;
	return vk::new_buffer(
		&self.allocator,
		usage: BUFFER_USAGE_TRANSFER_DST_BIT,
		properties: properties,
		data_size: size,
	);
}

<*
 Grows one frame slot's buffer to hold `needed` elements, doubling from what it
 held or from `initial`. The old contents are not kept.

 Only for a slot whose fence has been waited on: the old buffer is freed here,
 and the GPU must no longer be reading it. The new one is made first, so a
 failure leaves the old one in place.

 @param device_local : `For a buffer the GPU writes and reads and the CPU never maps.`
*>
fn void? Gpu.grow_slot_buffer(&self, vk::Memory* buffer, sz* capacity, sz needed, sz initial, sz element_size,
	bool device_local = false)
{
	if (*capacity >= needed) return;
	sz grown = *capacity > 0 ? *capacity : initial;
	while (grown < needed) grown *= 2;
	vk::Memory made = device_local
		? self.create_device_storage(grown * element_size)!
		: self.create_dynamic(grown * element_size)!;
	if (buffer.buffer != null) buffer.free();
	*buffer = made;
	*capacity = grown;
}
