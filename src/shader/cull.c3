<*
 GPU compute cluster and instance culling, as `ShaderDef`s.
*>
module three;

macro ShaderDef cull_clusters_def()
{
	ShaderSource[] sources = {
		{ .name = "cull_clusters", .file = ShaderFile.CULL_CLUSTERS_SHADY },
	};

	return (ShaderDef) { .name = "cull_clusters", .sources = sources };
}

macro ShaderDef cull_instances_def()
{
	ShaderSource[] sources = {
		{ .name = "cull_instances", .file = ShaderFile.CULL_INSTANCES_SHADY },
	};

	return (ShaderDef) { .name = "cull_instances", .sources = sources };
}
