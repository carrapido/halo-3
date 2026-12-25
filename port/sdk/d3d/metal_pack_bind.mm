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

void add_member(MetalPackLayout &layout, MTLStructMember *member);
ArrayShape array_shape(MTLStructMember *member);
bool is_written(MTLStructMember *member);
const MetalPackBinding *binding_at(const MetalPackGroup &group, uint32_t slot);
template <class Encoder>
void bind_stage(Encoder encoder, MetalPackResidency &residency, const MetalPackLayout &layout,
                const MetalPackGroup &group, uint32_t stage);
template <class Encoder>
void declare_resources(Encoder encoder, MetalPackResidency &residency, const MetalPackLayout &layout,
                       const MetalPackGroup &group, uint32_t stage);
void declare(id<MTLRenderCommandEncoder> encoder, id<MTLResource> resource, uint32_t uses);
void declare(id<MTLComputeCommandEncoder> encoder, id<MTLResource> resource, uint32_t uses);
MTLResourceUsage usage_of(uint32_t uses);
MTLRenderStages stages_of(uint32_t uses);
void set_arguments(id<MTLRenderCommandEncoder> encoder, uint32_t stage, const MetalPackArguments &arguments);
void set_arguments(id<MTLComputeCommandEncoder> encoder, uint32_t stage, const MetalPackArguments &arguments);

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

bool metal_pack_layout_fits(const MetalPackLayout &layout) { return layout.bytes <= k_metal_pack_max_argument_bytes; }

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
    arguments.bytes = layout.bytes;
    memset(arguments.data, 0, arguments.bytes);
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
    bind_stage(encoder, residency, layout, group, k_metal_pack_use_vertex);
    return true;
}

bool metal_pack_bind_fragment(id<MTLRenderCommandEncoder> encoder, MetalPackResidency &residency,
                              const MetalPackLayout &layout, const MetalPackGroup &group)
{
    bind_stage(encoder, residency, layout, group, k_metal_pack_use_fragment);
    return true;
}

bool metal_pack_bind_kernel(id<MTLComputeCommandEncoder> encoder, MetalPackResidency &residency,
                            const MetalPackLayout &layout, const MetalPackGroup &group)
{
    bind_stage(encoder, residency, layout, group, k_metal_pack_use_kernel);
    return true;
}

void metal_pack_bind_null_vertex_buffer(id<MTLRenderCommandEncoder> encoder, uint32_t buffer_index)
{
    [encoder setVertexBytes:k_xenos_vertex_null_buffer_data length:XENOS_VERTEX_NULL_BUFFER_SIZE atIndex:buffer_index];
}

namespace {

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

const MetalPackBinding *binding_at(const MetalPackGroup &group, uint32_t slot)
{
    const uint8_t index = slot < k_metal_pack_slots ? group.binding_of_slot[slot] : k_no_binding;
    return index != k_no_binding ? &group.bindings[index] : nullptr;
}

template <class Encoder>
void bind_stage(Encoder encoder, MetalPackResidency &residency, const MetalPackLayout &layout,
                const MetalPackGroup &group, uint32_t stage)
{
    declare_resources(encoder, residency, layout, group, stage);
    const MetalPackArguments arguments = metal_pack_arguments(layout, group);
    if (arguments.bytes != 0)
        set_arguments(encoder, stage, arguments);
}

template <class Encoder>
void declare_resources(Encoder encoder, MetalPackResidency &residency, const MetalPackLayout &layout,
                       const MetalPackGroup &group, uint32_t stage)
{
    for (const MetalPackMember &member : layout.members) {
        const MetalPackBinding *binding = binding_at(group, member.slot);
        if (binding == nullptr || binding->resource == nil)
            continue;
        const uint32_t uses = stage | (member.is_written ? k_metal_pack_use_write : 0u);
        if (const uint32_t missing = metal_pack_missing_uses(residency, binding->resource, uses))
            declare(encoder, binding->resource, missing);
    }
}

void declare(id<MTLRenderCommandEncoder> encoder, id<MTLResource> resource, uint32_t uses)
{
    [encoder useResource:resource usage:usage_of(uses) stages:stages_of(uses)];
}

void declare(id<MTLComputeCommandEncoder> encoder, id<MTLResource> resource, uint32_t uses)
{
    [encoder useResource:resource usage:usage_of(uses)];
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

void set_arguments(id<MTLRenderCommandEncoder> encoder, uint32_t stage, const MetalPackArguments &arguments)
{
    if (stage == k_metal_pack_use_vertex)
        [encoder setVertexBytes:arguments.data length:arguments.bytes atIndex:k_metal_pack_vertex_arguments];
    else
        [encoder setFragmentBytes:arguments.data length:arguments.bytes atIndex:k_metal_pack_fragment_arguments];
}

void set_arguments(id<MTLComputeCommandEncoder> encoder, uint32_t, const MetalPackArguments &arguments)
{
    [encoder setBytes:arguments.data length:arguments.bytes atIndex:k_metal_pack_vertex_arguments];
}

}
