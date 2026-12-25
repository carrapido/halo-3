#pragma once

#import <Foundation/Foundation.h>

#include <stddef.h>
#include <stdint.h>

#include "metal_pack_vertex.h"

constexpr uint32_t k_metal_pack_patch_control_points = 1;

struct MetalPackEdgeFactors {
    uint32_t stream = 0, offset = 0;
};

struct MetalPackPatchInput {
    MetalPackVertexInput vertex;
    MetalPackEdgeFactors factors;
    const char *refusal = nullptr;
};

bool metal_pack_hull_is_supported(const uint32_t *spirv, size_t word_count);

NSString *metal_pack_patch_source(NSString *source);

MetalPackPatchInput metal_pack_patch_input(NSString *domain_source, NSString *function_name,
                                           const MetalPackVertexShader &patch_vertex,
                                           const s_xenos_vertex_declaration &declaration);
