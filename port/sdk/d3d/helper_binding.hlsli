// port/sdk/d3d/helper_binding.hlsli: the binding of the port's compute helpers (edram_7e3, pwl_convert, depth_pack,
// display_gamma, resolve_scale, resolve_downscale), from one declaration per resource: built with dxc -spirv
// (port/tools/metal/shaders.py, then SPIRV-Cross to MSL for halo3.metallib), XE_VK keeps the [[vk::binding(i, 0)]] /
// [[vk::image_format]] attributes, which take precedence over the registers: descriptor set 0 bindings 0-2.
// Binding 0 (source / depth) is t0, binding 1 (destination) u0, binding 2 b0 (a cbuffer) or t1 (stencil).
#ifndef HELPER_BINDING_HLSLI
#define HELPER_BINDING_HLSLI

#ifdef __spirv__
#define XE_VK(...) __VA_ARGS__
#else
#define XE_VK(...)
#endif

// [RootSignature] is ignored by the SPIR-V build; kept so the helpers stay valid HLSL compute shaders.
#define XE_HELPER_ROOT_SIGNATURE \
    "DescriptorTable(SRV(t0, numDescriptors = 2, flags = DESCRIPTORS_VOLATILE), " \
    "UAV(u0, flags = DESCRIPTORS_VOLATILE | DATA_VOLATILE)), CBV(b0)"

#endif
