#include "metal_pack_patch.h"

#include <vector>

#include "../../shaders/shader_pack.h"
#include "metal_pack_pipeline.h"
#include "metal_vertex_fetch.h"

namespace {

constexpr uint32_t k_spirv_spacing_fractional_even = 2, k_spirv_vertex_order_cw = 4;
constexpr uint32_t k_spirv_triangles = 22, k_spirv_output_vertices = 26, k_spirv_output_vertices_words = 4;
constexpr uint32_t k_edge_factor_usage_index = 2;

const s_xenos_d3d_vertex_element *edge_factor_element(const s_xenos_vertex_declaration &declaration);
bool relocated_inputs(NSString *domain_source, NSString *function_name, const MetalPackVertexShader &patch_vertex,
                      std::vector<s_shader_pack_input> &out);
const s_shader_pack_input *input_named(const MetalPackVertexShader &shader, NSString *attribute);
void step_per_patch(const MetalPackVertexInput &input);

}

bool metal_pack_hull_is_supported(const uint32_t *spirv, size_t word_count)
{
    for (uint32_t mode : {k_spirv_triangles, k_spirv_spacing_fractional_even, k_spirv_vertex_order_cw})
        if (metal_pack_execution_mode(spirv, word_count, mode) == nullptr)
            return false;
    const uint32_t *vertices = metal_pack_execution_mode(spirv, word_count, k_spirv_output_vertices);
    return vertices != nullptr && vertices[0] >> 16 == k_spirv_output_vertices_words &&
           vertices[3] == k_metal_pack_patch_control_points;
}

NSString *metal_pack_patch_source(NSString *source)
{
    NSString *const unnumbered = @"[[ patch(triangle, 0) ]]";
    if (![source containsString:unnumbered])
        return nil;
    NSString *numbered = [NSString stringWithFormat:@"[[ patch(triangle, %u) ]]", k_metal_pack_patch_control_points];
    return [source stringByReplacingOccurrencesOfString:unnumbered withString:numbered];
}

MetalPackPatchInput metal_pack_patch_input(NSString *domain_source, NSString *function_name,
                                           const MetalPackVertexShader &patch_vertex,
                                           const s_xenos_vertex_declaration &declaration)
{
    MetalPackPatchInput input;
    std::vector<s_shader_pack_input> inputs;
    const s_xenos_d3d_vertex_element *factors = edge_factor_element(declaration);
    if (factors == nullptr) {
        input.refusal = "a vertex declaration without edge factors";
        return input;
    }
    if (!relocated_inputs(domain_source, function_name, patch_vertex, inputs)) {
        input.refusal = "a domain input the hull stage does not pass on";
        return input;
    }
    input.factors = {factors->stream, factors->offset};
    input.vertex =
        metal_pack_vertex_input(declaration, {inputs.data(), (uint32_t)inputs.size()}, declaration.stream_size);
    if (input.vertex.status != MetalPackVertexStatus::ok)
        return input;
    if (input.vertex.null_buffer_index != k_metal_pack_vertex_no_null_buffer)
        input.refusal = "a domain input its vertex declaration does not have";
    step_per_patch(input.vertex);
    return input;
}

namespace {

const s_xenos_d3d_vertex_element *edge_factor_element(const s_xenos_vertex_declaration &declaration)
{
    for (uint32_t i = 0; i < declaration.element_count; i++) {
        const s_xenos_d3d_vertex_element &element = declaration.elements[i];
        if (element.usage == k_xenos_declusage_texcoord && element.usage_index == k_edge_factor_usage_index &&
            element.type == (uint32_t)k_xenos_decltype_float3)
            return &element;
    }
    return nullptr;
}

bool relocated_inputs(NSString *domain_source, NSString *function_name, const MetalPackVertexShader &patch_vertex,
                      std::vector<s_shader_pack_input> &out)
{
    NSString *struct_name = [function_name stringByAppendingString:@"_in"];
    for (const MetalStageAttribute &attribute : metal_stage_attributes(domain_source, struct_name)) {
        const s_shader_pack_input *input = input_named(patch_vertex, attribute.name);
        if (input == nullptr)
            return false;
        out.push_back(*input);
        out.back().location = attribute.location;
    }
    return !out.empty();
}

const s_shader_pack_input *input_named(const MetalPackVertexShader &shader, NSString *attribute)
{
    for (uint32_t i = 0; i < shader.input_count; i++)
        if ([attribute isEqualToString:[@"in_var_" stringByAppendingString:@(shader.inputs[i].semantic)]])
            return &shader.inputs[i];
    return nullptr;
}

void step_per_patch(const MetalPackVertexInput &input)
{
    for (uint32_t streams = input.stream_mask; streams != 0; streams &= streams - 1u) {
        const uint32_t stream = (uint32_t)__builtin_ctz(streams);
        MTLVertexBufferLayoutDescriptor *layout = input.descriptor.layouts[k_metal_vertex_buffer_base + stream];
        layout.stepFunction = MTLVertexStepFunctionPerPatchControlPoint;
        layout.stepRate = 1;
    }
}

}
