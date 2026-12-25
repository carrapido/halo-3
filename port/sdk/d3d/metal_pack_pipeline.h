#pragma once

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <stddef.h>
#include <stdint.h>

#include <vector>

#include "gpu_backend.h"
#include "xenos_vertex.h"

constexpr uint32_t k_metal_stage_locations = 32;

struct MetalStageInterface {
    uint8_t components[k_metal_stage_locations] = {};
    uint32_t color_outputs = 0;
};

struct MetalStageAttribute {
    NSString *name;
    uint32_t location;
};

struct MetalPackFragmentConstants {
    uint32_t alpha_control = 0;
    float color_scale[GPU_MAX_COLOR_ATTACHMENTS] = {1.0f, 1.0f, 1.0f, 1.0f};
    float fragcoord_offset[2] = {};
};

struct MetalPackStrides {
    uint32_t stream[XENOS_VERTEX_MAX_STREAMS] = {};
};

struct MetalMathMode {
    const char *name;
    MTLMathMode mode;
    MTLMathFloatingPointFunctions functions;
};

struct MetalPowerFunction {
    const char *name;
    const char *call;
    const char *definition;
};

NSRange metal_struct_body(NSString *source, NSString *struct_name);

MetalStageInterface metal_stage_interface(NSString *source, NSString *struct_name);

std::vector<MetalStageAttribute> metal_stage_attributes(NSString *source, NSString *struct_name);

NSString *metal_stage_padding_member(uint32_t location, uint32_t components);

NSString *metal_matched_vertex_source(NSString *source, NSString *function_name,
                                      const MetalStageInterface &fragment_inputs);

bool metal_pack_module_is_drawable(NSString *source);

NSString *metal_pack_fragment_source(NSString *source, NSString *function_name);

MetalPackFragmentConstants metal_pack_fragment_constants(const s_gpu_graphics_state &state);

MTLFunctionConstantValues *metal_pack_constant_values(const MetalPackFragmentConstants &constants);

void metal_pack_mask_missing_outputs(MTLRenderPipelineDescriptor *descriptor, uint32_t color_outputs);

MetalPackStrides metal_pack_selected_strides(const uint32_t (&strides)[XENOS_VERTEX_MAX_STREAMS], uint32_t stream_mask);

MTLSize metal_pack_threadgroup_size(const uint32_t *spirv, size_t word_count, MTLSize fallback,
                                    NSUInteger max_total_threads);

const uint32_t *metal_pack_execution_mode(const uint32_t *spirv, size_t word_count, uint32_t mode);

const MetalMathMode *metal_math_mode(const char *name);

void metal_set_math_mode(MTLCompileOptions *options, const MetalMathMode &mode);

const MetalPowerFunction *metal_power_function(const char *name);

NSString *metal_pack_source_with_power(NSString *source, const MetalPowerFunction &power);
