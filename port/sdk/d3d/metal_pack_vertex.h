#pragma once

#import <Metal/Metal.h>

#include <stdint.h>

#include "xenos_vertex.h"

struct s_shader_pack_input;

constexpr uint32_t k_metal_pack_vertex_no_null_buffer = 0xffffffffu;

enum class MetalPackVertexStatus : uint32_t {
    ok,
    no_declaration,
    too_many_inputs,
    location_out_of_range,
    type_mismatch,
    no_free_binding,
    unsupported_format,
    unconverted_int32,
};

struct MetalPackVertexShader {
    const s_shader_pack_input *inputs;
    uint32_t input_count;
};

struct MetalPackVertexInput {
    MTLVertexDescriptor *descriptor = nil;
    uint32_t stream_mask = 0;
    uint32_t null_buffer_index = k_metal_pack_vertex_no_null_buffer;
    MetalPackVertexStatus status = MetalPackVertexStatus::ok;
    uint32_t failed_input = 0;
};

bool metal_pack_vertex_declaration(uint32_t vertex_type, uint32_t entry_point, s_xenos_vertex_declaration *out);

bool metal_pack_vertex_declaration_is_in_bounds(const s_xenos_vertex_declaration &declaration);

MetalPackVertexInput metal_pack_vertex_input(const s_xenos_vertex_declaration &declaration,
                                             const MetalPackVertexShader &shader,
                                             const uint32_t (&strides)[XENOS_VERTEX_MAX_STREAMS]);
