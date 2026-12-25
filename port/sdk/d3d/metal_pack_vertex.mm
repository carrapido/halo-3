#include "metal_pack_vertex.h"

#include <algorithm>

#include "../../shaders/shader_pack.h"
#include "gpu_backend.h"
#include "metal_vertex_fetch.h"

namespace {

constexpr uint32_t k_metal_vertex_attributes = 31;

uint32_t prt_transfer_type(uint32_t entry_point);
MetalPackVertexInput refused(MetalPackVertexStatus status, uint32_t failed_input);
MetalPackVertexStatus status_of_build(uint32_t build_result);
MetalPackVertexStatus attribute_status(const s_xenos_vertex_declaration &declaration, const s_shader_pack_input &input,
                                       const s_xenos_vertex_attribute &attribute);
MTLVertexFormat metal_vertex_format(uint32_t gpu_format);
bool reads_int32_as_float(const s_xenos_vertex_declaration &declaration, const s_shader_pack_input &input);
MetalPackVertexInput described(const s_xenos_vertex_declaration &declaration, const s_xenos_vertex_input &input,
                               const uint32_t (&strides)[XENOS_VERTEX_MAX_STREAMS]);
void describe_attribute(MTLVertexDescriptor *descriptor, const s_xenos_vertex_attribute &attribute);
void describe_stream(MTLVertexBufferLayoutDescriptor *layout, const s_xenos_vertex_declaration &declaration,
                     const s_xenos_vertex_binding &binding, uint32_t stride);
uint32_t stream_extent(const s_xenos_vertex_declaration &declaration, uint32_t stream);
void describe_constant(MTLVertexBufferLayoutDescriptor *layout, uint32_t size);

}

bool metal_pack_vertex_declaration(uint32_t vertex_type, uint32_t entry_point, s_xenos_vertex_declaration *out)
{
    return xenos_vertex_declaration_for_entry_point(vertex_type, entry_point, prt_transfer_type(entry_point), out) != 0;
}

bool metal_pack_vertex_declaration_is_in_bounds(const s_xenos_vertex_declaration &declaration)
{
    if (declaration.element_count > XENOS_VERTEX_MAX_ELEMENTS)
        return false;
    for (uint32_t i = 0; i < declaration.element_count; i++)
        if (declaration.elements[i].stream >= XENOS_VERTEX_MAX_STREAMS)
            return false;
    return true;
}

MetalPackVertexInput metal_pack_vertex_input(const s_xenos_vertex_declaration &declaration,
                                             const MetalPackVertexShader &shader,
                                             const uint32_t (&strides)[XENOS_VERTEX_MAX_STREAMS])
{
    s_xenos_vertex_input input;
    uint32_t failed_input = 0;
    const uint32_t build_result =
        xenos_vertex_input_build(&declaration, shader.inputs, shader.input_count, &input, &failed_input);
    if (build_result != k_xenos_vertex_input_ok)
        return refused(status_of_build(build_result), failed_input);
    for (uint32_t i = 0; i < shader.input_count; i++) {
        const MetalPackVertexStatus status = attribute_status(declaration, shader.inputs[i], input.attributes[i]);
        if (status != MetalPackVertexStatus::ok)
            return refused(status, i);
    }
    return described(declaration, input, strides);
}

namespace {

uint32_t prt_transfer_type(uint32_t entry_point)
{
    switch (entry_point) {
    case k_shader_pack_entry_static_prt_ambient: return 1;
    case k_shader_pack_entry_static_prt_linear: return 2;
    case k_shader_pack_entry_static_prt_quadratic: return 3;
    default: return 0;
    }
}

MetalPackVertexInput refused(MetalPackVertexStatus status, uint32_t failed_input)
{
    MetalPackVertexInput result;
    result.status = status;
    result.failed_input = failed_input;
    return result;
}

MetalPackVertexStatus status_of_build(uint32_t build_result)
{
    switch (build_result) {
    case k_xenos_vertex_input_too_many_inputs: return MetalPackVertexStatus::too_many_inputs;
    case k_xenos_vertex_input_no_free_binding: return MetalPackVertexStatus::no_free_binding;
    default: return MetalPackVertexStatus::type_mismatch;
    }
}

MetalPackVertexStatus attribute_status(const s_xenos_vertex_declaration &declaration, const s_shader_pack_input &input,
                                       const s_xenos_vertex_attribute &attribute)
{
    if (attribute.location >= k_metal_vertex_attributes)
        return MetalPackVertexStatus::location_out_of_range;
    if (metal_vertex_format(attribute.format) == MTLVertexFormatInvalid)
        return MetalPackVertexStatus::unsupported_format;
    if (reads_int32_as_float(declaration, input))
        return MetalPackVertexStatus::unconverted_int32;
    return MetalPackVertexStatus::ok;
}

MTLVertexFormat metal_vertex_format(uint32_t gpu_format)
{
    switch (gpu_format) {
    case k_gpu_format_r8g8b8a8_unorm: return MTLVertexFormatUChar4Normalized;
    case k_gpu_format_r8g8b8a8_snorm: return MTLVertexFormatChar4Normalized;
    case k_gpu_format_r8g8b8a8_uscaled:
    case k_gpu_format_r8g8b8a8_uint: return MTLVertexFormatUChar4;
    case k_gpu_format_r8g8b8a8_sscaled:
    case k_gpu_format_r8g8b8a8_sint: return MTLVertexFormatChar4;
    case k_gpu_format_b8g8r8a8_unorm: return MTLVertexFormatUChar4Normalized_BGRA;
    case k_gpu_format_a2b10g10r10_unorm: return MTLVertexFormatUInt1010102Normalized;
    case k_gpu_format_a2b10g10r10_snorm: return MTLVertexFormatInt1010102Normalized;
    case k_gpu_format_r16g16_unorm: return MTLVertexFormatUShort2Normalized;
    case k_gpu_format_r16g16_snorm: return MTLVertexFormatShort2Normalized;
    case k_gpu_format_r16g16_uscaled:
    case k_gpu_format_r16g16_uint: return MTLVertexFormatUShort2;
    case k_gpu_format_r16g16_sscaled:
    case k_gpu_format_r16g16_sint: return MTLVertexFormatShort2;
    case k_gpu_format_r16g16_sfloat: return MTLVertexFormatHalf2;
    case k_gpu_format_r16g16b16a16_unorm: return MTLVertexFormatUShort4Normalized;
    case k_gpu_format_r16g16b16a16_snorm: return MTLVertexFormatShort4Normalized;
    case k_gpu_format_r16g16b16a16_uscaled:
    case k_gpu_format_r16g16b16a16_uint: return MTLVertexFormatUShort4;
    case k_gpu_format_r16g16b16a16_sscaled:
    case k_gpu_format_r16g16b16a16_sint: return MTLVertexFormatShort4;
    case k_gpu_format_r16g16b16a16_sfloat: return MTLVertexFormatHalf4;
    case k_gpu_format_r32_uint: return MTLVertexFormatUInt;
    case k_gpu_format_r32_sint: return MTLVertexFormatInt;
    case k_gpu_format_r32_sfloat: return MTLVertexFormatFloat;
    case k_gpu_format_r32g32_uint: return MTLVertexFormatUInt2;
    case k_gpu_format_r32g32_sint: return MTLVertexFormatInt2;
    case k_gpu_format_r32g32_sfloat: return MTLVertexFormatFloat2;
    case k_gpu_format_r32g32b32_sfloat: return MTLVertexFormatFloat3;
    case k_gpu_format_r32g32b32a32_uint: return MTLVertexFormatUInt4;
    case k_gpu_format_r32g32b32a32_sint: return MTLVertexFormatInt4;
    case k_gpu_format_r32g32b32a32_sfloat: return MTLVertexFormatFloat4;
    default: return MTLVertexFormatInvalid;
    }
}

bool reads_int32_as_float(const s_xenos_vertex_declaration &declaration, const s_shader_pack_input &input)
{
    s_xenos_vertex_input alone;
    xenos_vertex_input_build(&declaration, &input, 1, &alone, nullptr);
    return (alone.conversion_mask & (1u << k_xenos_vertex_convert_int32_to_float)) != 0;
}

MetalPackVertexInput described(const s_xenos_vertex_declaration &declaration, const s_xenos_vertex_input &input,
                               const uint32_t (&strides)[XENOS_VERTEX_MAX_STREAMS])
{
    MetalPackVertexInput result;
    result.descriptor = [MTLVertexDescriptor vertexDescriptor];
    for (uint32_t i = 0; i < input.attribute_count; i++)
        describe_attribute(result.descriptor, input.attributes[i]);
    for (uint32_t i = 0; i < input.binding_count; i++) {
        const s_xenos_vertex_binding &binding = input.bindings[i];
        const uint32_t buffer_index = k_metal_vertex_buffer_base + binding.binding;
        MTLVertexBufferLayoutDescriptor *layout = result.descriptor.layouts[buffer_index];
        if (binding.binding == input.null_binding) {
            result.null_buffer_index = buffer_index;
            describe_constant(layout, XENOS_VERTEX_NULL_BUFFER_SIZE);
        } else {
            result.stream_mask |= 1u << binding.binding;
            describe_stream(layout, declaration, binding, strides[binding.binding]);
        }
    }
    return result;
}

void describe_attribute(MTLVertexDescriptor *descriptor, const s_xenos_vertex_attribute &attribute)
{
    MTLVertexAttributeDescriptor *target = descriptor.attributes[attribute.location];
    target.format = metal_vertex_format(attribute.format);
    target.offset = attribute.offset;
    target.bufferIndex = k_metal_vertex_buffer_base + attribute.binding;
}

void describe_stream(MTLVertexBufferLayoutDescriptor *layout, const s_xenos_vertex_declaration &declaration,
                     const s_xenos_vertex_binding &binding, uint32_t stride)
{
    if (stride == 0) {
        describe_constant(layout, stream_extent(declaration, binding.binding));
        return;
    }
    layout.stride = stride;
    layout.stepFunction = binding.input_rate == k_xenos_vertex_rate_instance ? MTLVertexStepFunctionPerInstance
                                                                             : MTLVertexStepFunctionPerVertex;
}

uint32_t stream_extent(const s_xenos_vertex_declaration &declaration, uint32_t stream)
{
    uint32_t extent = 0;
    for (uint32_t i = 0; i < declaration.element_count; i++) {
        const s_xenos_d3d_vertex_element &element = declaration.elements[i];
        s_xenos_vertex_format format;
        if (element.stream == stream &&
            xenos_vertex_format_from_d3d_type(element.type, k_xenos_vertex_base_float, &format))
            extent = std::max(extent, element.offset + format.size);
    }
    return extent;
}

void describe_constant(MTLVertexBufferLayoutDescriptor *layout, uint32_t size)
{
    layout.stride = size;
    layout.stepFunction = MTLVertexStepFunctionConstant;
    layout.stepRate = 0;
}

}
