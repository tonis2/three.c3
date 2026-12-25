<*
 The ambient occlusion pass and its bilateral blur, as `ShaderDef`s.
 `shaders/ambient_occlusion.shady` uses `AoPush` and
 `shaders/ambient_occlusion_blur.shady` uses `AoBlurPush`.
*>
module three;

macro ShaderDef ambient_occlusion_def()
{
	ShaderSource[] sources = {
		{ .name = "ambient_occlusion", .file = ShaderFile.AMBIENT_OCCLUSION_SHADY },
	};

	return (ShaderDef) { .name = "ambient_occlusion", .sources = sources };
}

macro ShaderDef ambient_occlusion_blur_def()
{
	ShaderSource[] sources = {
		{ .name = "ambient_occlusion_blur", .file = ShaderFile.AMBIENT_OCCLUSION_BLUR_SHADY },
	};

	return (ShaderDef) { .name = "ambient_occlusion_blur", .sources = sources };
}
