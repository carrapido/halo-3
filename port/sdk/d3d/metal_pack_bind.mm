#include "metal_pack_bind.h"

#include <algorithm>
#include <string.h>

#include "xenos_vertex.h"

namespace {

constexpr uint32_t k_member_bytes = 8;
constexpr uint8_t k_no_binding = 0xff;

struct ArrayShape {
    uint32_t count, slot_step;
};

ArrayShape array_shape(MTLStructMember *member)
{
    if (member.dataType != MTLDataTypeArray)
        return {1, 0};
    MTLArrayType *array = member.arrayType;
    return {(uint32_t)array.arrayLength, std::max((uint32_t)array.argumentIndexStride, 1u)};
}

bool is_written(MTLStructMember *member)
{
    MTLPointerType *pointer =
        member.dataType == MTLDataTypeArray ? member.arrayType.elementPointerType : member.pointerType;
    return pointer != nil && pointer.access != MTLBindingAccessReadOnly;
}

void add_member(MetalPackLayout &layout, MTLStructMember *member)
{
    const ArrayShape shape = array_shape(member);
    for (uint32_t i = 0; i < shape.count; i++) {
        const uint32_t offset = (uint32_t)member.offset + i * k_member_bytes;
        const uint32_t slot = (uint32_t)member.argumentIndex + i * shape.slot_step;
        layout.members.push_back({(uint16_t)slot, (uint16_t)offset, is_written(member)});
        layout.bytes = std::max(layout.bytes, offset + k_member_bytes);
    }
}

const MetalPackBinding *binding_at(const MetalPackGroup &group, uint32_t slot)
{
    const uint8_t index = slot < k_metal_pack_slots ? group.binding_of_slot[slot] : k_no_binding;
    return index != k_no_binding ? &group.bindings[index] : nullptr;
}

template <class Declare>
void declare_resources(MetalPackResidency &residency, const MetalPackLayout &layout, const MetalPackGroup &group,
                       uint32_t stage, Declare declare)
{
    for (const MetalPackMember &member : layout.members) {
        const MetalPackBinding *binding = binding_at(group, member.slot);
        if (binding == nullptr || binding->resource == nil)
            continue;
        const uint32_t uses = stage | (member.is_written ? k_metal_pack_use_write : 0u);
        if (const uint32_t missing = metal_pack_missing_uses(residency, binding->resource, uses))
            declare(binding->resource, missing);
    }
}

MTLResourceUsage usage_of(uint32_t uses)
{
    return (uses & k_metal_pack_use_write) != 0 ? MTLResourceUsageRead | MTLResourceUsageWrite : MTLResourceUsageRead;
}

MTLRenderStages stages_of(uint32_t uses)
{
    return ((uses & k_metal_pack_use_vertex) != 0 ? MTLRenderStageVertex : 0) |
           ((uses & k_metal_pack_use_fragment) != 0 ? MTLRenderStageFragment : 0);
}

void declare_render(id<MTLRenderCommandEncoder> encoder, MetalPackResidency &residency, const MetalPackLayout &layout,
                    const MetalPackGroup &group, uint32_t stage)
{
    declare_resources(residency, layout, group, stage, [&](id<MTLResource> resource, uint32_t uses) {
        [encoder useResource:resource usage:usage_of(uses) stages:stages_of(uses)];
    });
}

bool fits(const MetalPackLayout &layout) { return layout.bytes <= k_metal_pack_max_argument_bytes; }

}

MetalPackLayout metal_pack_layout(NSArray<id<MTLBinding>> *bindings, uint32_t buffer_index)
{
    MetalPackLayout layout;
    for (id<MTLBinding> binding in bindings)
        if (binding.type == MTLBindingTypeBuffer && binding.index == buffer_index)
            for (MTLStructMember *member in ((id<MTLBufferBinding>)binding).bufferStructType.members)
                add_member(layout, member);
    return layout;
}

void metal_pack_group_reset(MetalPackGroup &group)
{
    group.count = 0;
    memset(group.binding_of_slot, k_no_binding, sizeof(group.binding_of_slot));
}

bool metal_pack_group_write(MetalPackGroup &group, uint32_t slot, uint64_t value, id<MTLResource> resource)
{
    if (slot >= k_metal_pack_slots)
        return false;
    uint8_t &index = group.binding_of_slot[slot];
    if (index == k_no_binding) {
        if (group.count == k_metal_pack_max_bindings)
            return false;
        index = (uint8_t)group.count++;
    }
    group.bindings[index] = {value, resource};
    return true;
}

MetalPackArguments metal_pack_arguments(const MetalPackLayout &layout, const MetalPackGroup &group)
{
    MetalPackArguments arguments;
    arguments.bytes = fits(layout) ? layout.bytes : 0;
    memset(arguments.data, 0, arguments.bytes);
    if (arguments.bytes == 0)
        return arguments;
    for (const MetalPackMember &member : layout.members)
        if (const MetalPackBinding *binding = binding_at(group, member.slot))
            memcpy(arguments.data + member.offset, &binding->value, sizeof(binding->value));
    return arguments;
}

void metal_pack_begin_encoder(MetalPackResidency &residency) { residency.encoder++; }

uint32_t metal_pack_missing_uses(MetalPackResidency &residency, id<MTLResource> resource, uint32_t uses)
{
    const void *key = (__bridge const void *)resource;
    const uint64_t hash = ((uintptr_t)key >> 4) * 11400714819323198485ull;
    MetalPackResidency::Entry &entry = residency.entries[(hash >> 32) % k_metal_pack_tracked_resources];
    const bool is_known = entry.resource == key && entry.encoder == residency.encoder;
    const uint32_t declared = is_known ? entry.uses : 0;
    if ((uses & ~declared) == 0)
        return 0;
    entry = {key, residency.encoder, declared | uses};
    return entry.uses;
}

bool metal_pack_bind_vertex(id<MTLRenderCommandEncoder> encoder, MetalPackResidency &residency,
                            const MetalPackLayout &layout, const MetalPackGroup &group)
{
    if (!fits(layout))
        return false;
    const MetalPackArguments arguments = metal_pack_arguments(layout, group);
    declare_render(encoder, residency, layout, group, k_metal_pack_use_vertex);
    if (arguments.bytes != 0)
        [encoder setVertexBytes:arguments.data length:arguments.bytes atIndex:k_metal_pack_vertex_arguments];
    return true;
}

bool metal_pack_bind_fragment(id<MTLRenderCommandEncoder> encoder, MetalPackResidency &residency,
                              const MetalPackLayout &layout, const MetalPackGroup &group)
{
    if (!fits(layout))
        return false;
    const MetalPackArguments arguments = metal_pack_arguments(layout, group);
    declare_render(encoder, residency, layout, group, k_metal_pack_use_fragment);
    if (arguments.bytes != 0)
        [encoder setFragmentBytes:arguments.data length:arguments.bytes atIndex:k_metal_pack_fragment_arguments];
    return true;
}

bool metal_pack_bind_kernel(id<MTLComputeCommandEncoder> encoder, MetalPackResidency &residency,
                            const MetalPackLayout &layout, const MetalPackGroup &group)
{
    if (!fits(layout))
        return false;
    const MetalPackArguments arguments = metal_pack_arguments(layout, group);
    declare_resources(residency, layout, group, k_metal_pack_use_kernel, [&](id<MTLResource> resource, uint32_t uses) {
        [encoder useResource:resource usage:usage_of(uses)];
    });
    if (arguments.bytes != 0)
        [encoder setBytes:arguments.data length:arguments.bytes atIndex:k_metal_pack_vertex_arguments];
    return true;
}

void metal_pack_bind_null_vertex_buffer(id<MTLRenderCommandEncoder> encoder, uint32_t buffer_index)
{
    [encoder setVertexBytes:k_xenos_vertex_null_buffer_data length:XENOS_VERTEX_NULL_BUFFER_SIZE atIndex:buffer_index];
}
