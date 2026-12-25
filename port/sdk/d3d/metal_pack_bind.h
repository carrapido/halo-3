#pragma once

#import <Metal/Metal.h>

#include <stdint.h>
#include <vector>

constexpr uint32_t k_metal_pack_slots = 320;
constexpr uint32_t k_metal_pack_max_bindings = 64;
constexpr uint32_t k_metal_pack_max_argument_bytes = k_metal_pack_max_bindings * 8;
constexpr uint32_t k_metal_pack_tracked_resources = 1024;
constexpr uint32_t k_metal_pack_vertex_arguments = 0;
constexpr uint32_t k_metal_pack_fragment_arguments = 1;

enum MetalPackUse : uint32_t {
    k_metal_pack_use_vertex = 1u << 0,
    k_metal_pack_use_fragment = 1u << 1,
    k_metal_pack_use_kernel = 1u << 2,
    k_metal_pack_use_write = 1u << 3,
};

struct MetalPackMember {
    uint16_t slot;
    uint16_t offset;
    bool is_written;
};

struct MetalPackLayout {
    uint32_t bytes = 0;
    std::vector<MetalPackMember> members;
};

struct MetalPackBinding {
    uint64_t value;
    __unsafe_unretained id<MTLResource> resource;
};

struct MetalPackGroup {
    uint32_t count;
    uint8_t binding_of_slot[k_metal_pack_slots];
    MetalPackBinding bindings[k_metal_pack_max_bindings];
};

struct MetalPackArguments {
    uint32_t bytes;
    alignas(16) uint8_t data[k_metal_pack_max_argument_bytes];
};

struct MetalPackResidency {
    struct Entry {
        const void *resource;
        uint32_t encoder;
        uint32_t uses;
    };
    uint32_t encoder = 0;
    Entry entries[k_metal_pack_tracked_resources] = {};
};

MetalPackLayout metal_pack_layout(NSArray<id<MTLBinding>> *bindings, uint32_t buffer_index);

bool metal_pack_layout_fits(const MetalPackLayout &layout);

void metal_pack_group_reset(MetalPackGroup &group);

bool metal_pack_group_write(MetalPackGroup &group, uint32_t slot, uint64_t value, id<MTLResource> resource);

MetalPackArguments metal_pack_arguments(const MetalPackLayout &layout, const MetalPackGroup &group);

void metal_pack_begin_encoder(MetalPackResidency &residency);

uint32_t metal_pack_missing_uses(MetalPackResidency &residency, id<MTLResource> resource, uint32_t uses);

void metal_pack_bind_vertex(id<MTLRenderCommandEncoder> encoder, MetalPackResidency &residency,
                            const MetalPackLayout &layout, const MetalPackGroup &group);

void metal_pack_bind_fragment(id<MTLRenderCommandEncoder> encoder, MetalPackResidency &residency,
                              const MetalPackLayout &layout, const MetalPackGroup &group);

void metal_pack_bind_kernel(id<MTLComputeCommandEncoder> encoder, MetalPackResidency &residency,
                            const MetalPackLayout &layout, const MetalPackGroup &group);

void metal_pack_bind_null_vertex_buffer(id<MTLRenderCommandEncoder> encoder, uint32_t buffer_index);
