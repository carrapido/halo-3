#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <math.h>
#include <string.h>

#include <array>
#include <random>
#include <string>
#include <vector>

#include "../../sdk/d3d/metal_pack_vertex.h"
#include "../../sdk/d3d/metal_vertex_fetch.h"
#include "../../shaders/shader_pack.h"
#include "pack_test_support.h"

namespace {

constexpr uint32_t k_capture_index = 30, k_window_index = 29, k_locations = 32, k_components = 4;
constexpr uint32_t k_stream_bytes = 4096, k_unwritten = 0xdeadbeefu, k_null = 0xffffffffu;
constexpr uint32_t k_drawn_vertices = 16, k_element_offset = 4;
constexpr uint32_t k_edge_words[] = {0x00000000u, 0xffffffffu, 0x80808080u, 0x7f7f7f7fu,
                                     0x80008000u, 0x7fff7fffu, 0xc0080200u, 0x80100400u};

struct Read {
    s_shader_pack_input input;
    uint32_t element;
};

struct Window {
    uint32_t first_vertex = 0, first_instance = 0, instances = 1;
};

struct Case {
    std::string name;
    s_xenos_vertex_declaration reference;
    std::vector<Read> reads;
    bool passes_declaration = true;
    uint32_t vertex_type = k_shader_pack_vertex_world;
    uint32_t entry_point = k_shader_pack_entry_default;
    std::array<uint32_t, XENOS_VERTEX_MAX_STREAMS> strides = {};
    Window window;
};

struct Field {
    uint32_t bit, width;
};

using Streams = std::array<std::vector<uint8_t>, XENOS_VERTEX_MAX_STREAMS>;
using Vector = std::array<double, k_components>;

std::mt19937 g_random(20261224);

uint32_t vertex_format_of(uint32_t type) { return type & 0x3fu; }

bool is_half(uint32_t type)
{
    return vertex_format_of(type) == k_xenos_vertex_format_16_16_float ||
           vertex_format_of(type) == k_xenos_vertex_format_16_16_16_16_float;
}

bool is_float(uint32_t type)
{
    const uint32_t format = vertex_format_of(type);
    return (format >= k_xenos_vertex_format_32_float && format <= k_xenos_vertex_format_32_32_32_32_float) ||
           format == k_xenos_vertex_format_32_32_32_float;
}

bool is_requantized(uint32_t type)
{
    return vertex_format_of(type) == k_xenos_vertex_format_11_11_10 ||
           vertex_format_of(type) == k_xenos_vertex_format_10_11_11;
}

std::vector<Field> fields_of(uint32_t type)
{
    switch (vertex_format_of(type)) {
    case k_xenos_vertex_format_8_8_8_8: return {{0, 8}, {8, 8}, {16, 8}, {24, 8}};
    case k_xenos_vertex_format_2_10_10_10: return {{0, 10}, {10, 10}, {20, 10}, {30, 2}};
    case k_xenos_vertex_format_10_11_11: return {{0, 11}, {11, 11}, {22, 10}};
    case k_xenos_vertex_format_11_11_10: return {{0, 10}, {10, 11}, {21, 11}};
    case k_xenos_vertex_format_16_16:
    case k_xenos_vertex_format_16_16_float: return {{0, 16}, {16, 16}};
    case k_xenos_vertex_format_16_16_16_16:
    case k_xenos_vertex_format_16_16_16_16_float: return {{0, 16}, {16, 16}, {32, 16}, {48, 16}};
    case k_xenos_vertex_format_32:
    case k_xenos_vertex_format_32_float: return {{0, 32}};
    case k_xenos_vertex_format_32_32:
    case k_xenos_vertex_format_32_32_float: return {{0, 32}, {32, 32}};
    case k_xenos_vertex_format_32_32_32_float: return {{0, 32}, {32, 32}, {64, 32}};
    default: return {{0, 32}, {32, 32}, {64, 32}, {96, 32}};
    }
}

uint32_t element_size(uint32_t type)
{
    const Field last = fields_of(type).back();
    return (last.bit + last.width) / 8;
}

uint64_t read_field(const uint8_t *element, Field field)
{
    uint64_t value = 0;
    for (uint32_t i = 0; i < field.width; i++) {
        const uint32_t bit = field.bit + i;
        value |= (uint64_t)((element[bit / 8] >> (bit % 8)) & 1u) << i;
    }
    return value;
}

double decode_component(uint32_t type, const uint8_t *element, Field field)
{
    const uint32_t raw = (uint32_t)read_field(element, field);
    if (is_float(type)) {
        float value;
        memcpy(&value, &raw, sizeof(value));
        return value;
    }
    if (is_half(type)) {
        const uint16_t bits = (uint16_t)raw;
        __fp16 value;
        memcpy(&value, &bits, sizeof(value));
        return value;
    }
    const bool is_signed = ((type >> 8) & 1u) != 0, is_integer = ((type >> 9) & 1u) != 0;
    const double value = is_signed && (raw >> (field.width - 1)) != 0 ? (double)raw - ldexp(1.0, (int)field.width)
                                                                       : (double)raw;
    if (is_integer)
        return value;
    const double scale = ldexp(1.0, (int)field.width - (is_signed ? 1 : 0)) - 1.0;
    return fmax(value / scale, -1.0);
}

Vector decode_element(uint32_t type, const uint8_t *element)
{
    const std::vector<Field> fields = fields_of(type);
    Vector out;
    for (uint32_t c = 0; c < k_components; c++) {
        const uint32_t source = (type >> (10 + 3 * c)) & 7u;
        out[c] = source < 4 ? decode_component(type, element, fields[source]) : source == 4 ? 0.0 : 1.0;
    }
    return out;
}

bool is_instanced(const Case &test, uint32_t stream)
{
    return (test.reference.instance_stream_mask & (1u << stream)) != 0;
}

Vector expected_value(const Case &test, const Read &read, const Streams &streams, uint32_t vertex, uint32_t instance)
{
    if (read.element == k_null)
        return read.input.base_type == k_shader_pack_input_float ? Vector{0, 0, 0, 1} : Vector{0, 0, 0, 0};
    const s_xenos_d3d_vertex_element &element = test.reference.elements[read.element];
    const uint32_t index = is_instanced(test, element.stream) ? instance : vertex;
    const uint8_t *source = streams[element.stream].data() + element.offset + index * test.strides[element.stream];
    return decode_element(element.type, source);
}

uint8_t ordinary_float_byte() { return (uint8_t)(0x3c + g_random() % 8 + g_random() % 2 * 0x80); }

void fill_element(uint8_t *element, uint32_t type, uint32_t vertex)
{
    const uint32_t size = element_size(type);
    for (uint32_t i = 0; i < size; i++) {
        if (is_float(type) || is_half(type))
            element[i] = ordinary_float_byte();
        else if (vertex < std::size(k_edge_words))
            element[i] = (uint8_t)(k_edge_words[vertex] >> (8 * (i % 4)));
    }
}

Streams random_streams(const Case &test)
{
    Streams streams;
    for (std::vector<uint8_t> &bytes : streams) {
        bytes.resize(k_stream_bytes);
        for (uint8_t &byte : bytes)
            byte = (uint8_t)g_random();
    }
    for (uint32_t e = 0; e < test.reference.element_count; e++) {
        const s_xenos_d3d_vertex_element &element = test.reference.elements[e];
        const uint32_t stride = test.strides[element.stream];
        const uint32_t vertices = stride == 0 ? 1 : (k_stream_bytes - element.offset - 16) / stride;
        for (uint32_t v = 0; v < vertices; v++)
            fill_element(streams[element.stream].data() + element.offset + v * stride, element.type, v);
    }
    return streams;
}

Streams converted_streams(const Case &test, const Streams &raw)
{
    Streams converted = raw;
    for (uint32_t s = 0; s < XENOS_VERTEX_MAX_STREAMS; s++) {
        const uint32_t stride = test.strides[s] != 0 ? test.strides[s] : test.reference.stream_size[s];
        if (stride != 0 && stride >= test.reference.stream_size[s])
            xenos_vertex_convert_stream(&test.reference, s, raw[s].data(), converted[s].data(), k_stream_bytes / stride,
                                        stride, 0);
    }
    return converted;
}

std::string msl_type(const s_shader_pack_input &input)
{
    const char *names[] = {"float", "int", "uint"};
    std::string type = names[input.base_type];
    if (input.component_count > 1)
        type += std::to_string(input.component_count);
    return type;
}

std::string capture_source(const std::vector<Read> &reads)
{
    std::string members, stores;
    for (const Read &read : reads) {
        const std::string location = std::to_string(read.input.location), name = "a" + location;
        members += "    " + msl_type(read.input) + " " + name + " [[attribute(" + location + ")]];\n";
        for (uint32_t c = 0; c < read.input.component_count; c++) {
            const std::string component =
                read.input.component_count > 1 ? "in." + name + "[" + std::to_string(c) + "]" : "in." + name;
            stores += "    out[slot + " + std::to_string(read.input.location * k_components + c) +
                      "] = as_type<uint>(" + component + ");\n";
        }
    }
    return "#include <metal_stdlib>\nusing namespace metal;\nstruct In {\n" + members +
           "};\nvertex void capture(In in [[stage_in]], uint vertex_index [[vertex_id]], "
           "uint instance_index [[instance_id]], constant uint4 &window [[buffer(" +
           std::to_string(k_window_index) + ")]], device uint *out [[buffer(" + std::to_string(k_capture_index) +
           ")]])\n{\n    uint slot = ((vertex_index - window.x) * window.z + instance_index - window.y) * " +
           std::to_string(k_locations * k_components) + ";\n" + stores + "}\n";
}

id<MTLRenderPipelineState> make_pipeline(const Case &test, MTLVertexDescriptor *descriptor)
{
    NSError *error = nil;
    id<MTLLibrary> library = [g_device newLibraryWithSource:@(capture_source(test.reads).c_str()) options:nil
                                                      error:&error];
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:@"capture"];
    d.vertexDescriptor = descriptor;
    d.rasterizationEnabled = NO;
    id<MTLRenderPipelineState> pipeline =
        d.vertexFunction == nil ? nil : [g_device newRenderPipelineStateWithDescriptor:d error:&error];
    if (pipeline == nil)
        expect(false, test.name + ": " + error.localizedDescription.UTF8String);
    return pipeline;
}

void bind_streams(id<MTLRenderCommandEncoder> encoder, const MetalPackVertexInput &input, const Streams &streams)
{
    for (uint32_t s = 0; s < XENOS_VERTEX_MAX_STREAMS; s++)
        if ((input.stream_mask & (1u << s)) != 0)
            [encoder setVertexBytes:streams[s].data() length:k_stream_bytes atIndex:k_metal_vertex_buffer_base + s];
    if (input.null_buffer_index != k_metal_pack_vertex_no_null_buffer)
        [encoder setVertexBytes:k_xenos_vertex_null_buffer_data length:XENOS_VERTEX_NULL_BUFFER_SIZE
                        atIndex:input.null_buffer_index];
}

std::vector<uint32_t> draw(const Case &test, const MetalPackVertexInput &input,
                           id<MTLRenderPipelineState> pipeline, const Streams &streams)
{
    const uint32_t words = k_drawn_vertices * test.window.instances * k_locations * k_components;
    const std::vector<uint32_t> unwritten(words, k_unwritten);
    id<MTLBuffer> capture = [g_device newBufferWithBytes:unwritten.data() length:words * sizeof(uint32_t)
                                                 options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> commands = [g_queue commandBuffer];
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.renderTargetWidth = pass.renderTargetHeight = 16;
    pass.defaultRasterSampleCount = 1;
    id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
    [encoder setRenderPipelineState:pipeline];
    bind_streams(encoder, input, streams);
    const uint32_t window[k_components] = {test.window.first_vertex, test.window.first_instance, test.window.instances};
    [encoder setVertexBytes:window length:sizeof(window) atIndex:k_window_index];
    [encoder setVertexBuffer:capture offset:0 atIndex:k_capture_index];
    [encoder drawPrimitives:MTLPrimitiveTypePoint vertexStart:test.window.first_vertex vertexCount:k_drawn_vertices
              instanceCount:test.window.instances baseInstance:test.window.first_instance];
    [encoder endEncoding];
    [commands commit];
    [commands waitUntilCompleted];
    if (commands.error != nil)
        expect(false, test.name + ": " + commands.error.localizedDescription.UTF8String);
    const uint32_t *contents = (const uint32_t *)capture.contents;
    return std::vector<uint32_t>(contents, contents + words);
}

double tolerance_of(const Case &test, const Read &read, double expected)
{
    if (read.element != k_null && is_requantized(test.reference.elements[read.element].type))
        return 1.0 / 511.0;
    return 1e-6 * fmax(1.0, fabs(expected));
}

bool matches(uint32_t word, const s_shader_pack_input &input, double expected, double tolerance)
{
    if (word == k_unwritten)
        return false;
    if (input.base_type == k_shader_pack_input_int)
        return (double)(int32_t)word == expected;
    if (input.base_type == k_shader_pack_input_uint)
        return (double)word == expected;
    float value;
    memcpy(&value, &word, sizeof(value));
    return fabs(value - expected) <= tolerance;
}

bool read_matches(const Case &test, const Read &read, const Streams &streams, const std::vector<uint32_t> &captured)
{
    for (uint32_t v = 0; v < k_drawn_vertices; v++)
        for (uint32_t i = 0; i < test.window.instances; i++) {
            const Vector expected = expected_value(test, read, streams, test.window.first_vertex + v,
                                                   test.window.first_instance + i);
            const uint32_t slot = (v * test.window.instances + i) * k_locations + read.input.location;
            for (uint32_t c = 0; c < read.input.component_count; c++) {
                const uint32_t word = captured[slot * k_components + c];
                if (!matches(word, read.input, expected[c], tolerance_of(test, read, expected[c]))) {
                    printf("     vertex %u instance %u component %u: got %08x, expected %.9g\n", v, i, c, word,
                           expected[c]);
                    return false;
                }
            }
        }
    return true;
}

uint32_t expected_stream_mask(const Case &test)
{
    uint32_t mask = 0;
    for (const Read &read : test.reads)
        if (read.element != k_null)
            mask |= 1u << test.reference.elements[read.element].stream;
    return mask;
}

uint32_t expected_null_index(const Case &test)
{
    bool reads_null = false;
    for (const Read &read : test.reads)
        reads_null |= read.element == k_null;
    if (!reads_null)
        return k_metal_pack_vertex_no_null_buffer;
    uint32_t stream = XENOS_VERTEX_MAX_STREAMS - 1;
    while ((test.reference.stream_mask & (1u << stream)) != 0)
        stream--;
    return k_metal_vertex_buffer_base + stream;
}

std::vector<s_shader_pack_input> inputs_of(const std::vector<Read> &reads)
{
    std::vector<s_shader_pack_input> inputs;
    for (const Read &read : reads)
        inputs.push_back(read.input);
    return inputs;
}

s_xenos_vertex_declaration passed_declaration(const Case &test)
{
    if (test.passes_declaration)
        return test.reference;
    s_xenos_vertex_declaration derived;
    expect(metal_pack_vertex_declaration(test.vertex_type, test.entry_point, &derived) != 0,
           test.name + ": the vertex type and entry point choose a declaration");
    return derived;
}

MetalPackVertexInput build(const Case &test)
{
    const std::vector<s_shader_pack_input> inputs = inputs_of(test.reads);
    const MetalPackVertexShader shader = {inputs.data(), (uint32_t)inputs.size()};
    uint32_t strides[XENOS_VERTEX_MAX_STREAMS];
    memcpy(strides, test.strides.data(), sizeof(strides));
    return metal_pack_vertex_input(passed_declaration(test), shader, strides);
}

void check_values(const Case &test)
{
    const MetalPackVertexInput input = build(test);
    expect(input.status == MetalPackVertexStatus::ok && input.descriptor != nil,
           test.name + ": status " + std::to_string((uint32_t)input.status));
    if (input.descriptor == nil)
        return;
    expect(input.stream_mask == expected_stream_mask(test), test.name + ": stream mask");
    expect(input.null_buffer_index == expected_null_index(test), test.name + ": null buffer index");
    id<MTLRenderPipelineState> pipeline = make_pipeline(test, input.descriptor);
    if (pipeline == nil)
        return;
    const Streams raw = random_streams(test);
    const std::vector<uint32_t> captured = draw(test, input, pipeline, converted_streams(test, raw));
    for (const Read &read : test.reads)
        expect(read_matches(test, read, raw, captured), test.name + ": " + read.input.semantic);
}

s_xenos_vertex_declaration declaration_of(const std::vector<s_xenos_d3d_vertex_element> &elements)
{
    std::vector<s_xenos_d3d_vertex_element> terminated = elements;
    terminated.push_back({0xff, 0, (uint32_t)k_xenos_decltype_unused, 0, 0, 0});
    s_xenos_vertex_declaration declaration;
    expect(xenos_vertex_declaration_from_d3d(terminated.data(), &declaration) != 0, "test declaration");
    return declaration;
}

s_xenos_vertex_declaration table_declaration(uint32_t vertex_type, uint32_t lighting, uint32_t transfer)
{
    s_xenos_vertex_declaration declaration;
    expect(xenos_vertex_declaration_build(vertex_type, lighting, transfer, &declaration) != 0, "table declaration");
    return declaration;
}

s_xenos_d3d_vertex_element texcoord(uint32_t type, uint16_t stream = 0, uint8_t usage_index = 0)
{
    return {stream, k_element_offset, type, 0, k_xenos_declusage_texcoord, usage_index};
}

Case single_element_case(const std::string &name, uint32_t type, uint32_t base_type, uint32_t components)
{
    Case test;
    test.name = name;
    test.reference = declaration_of({texcoord(type)});
    test.reads = {{{"TEXCOORD0", 3, components, base_type}, 0}};
    test.strides[0] = test.reference.stream_size[0] + 8;
    return test;
}

void test_formats()
{
    const struct {
        const char *name;
        uint32_t type, base_type, components;
    } formats[] = {
        {"float1", k_xenos_decltype_float1, k_shader_pack_input_float, 1},
        {"float2", k_xenos_decltype_float2, k_shader_pack_input_float, 2},
        {"float3", k_xenos_decltype_float3, k_shader_pack_input_float, 3},
        {"float4", k_xenos_decltype_float4, k_shader_pack_input_float, 4},
        {"float16_2", k_xenos_decltype_float16_2, k_shader_pack_input_float, 2},
        {"float16_4", k_xenos_decltype_float16_4, k_shader_pack_input_float, 4},
        {"ubyte4n", k_xenos_decltype_ubyte4n, k_shader_pack_input_float, 4},
        {"byte4n", k_xenos_decltype_byte4n, k_shader_pack_input_float, 4},
        {"d3dcolor", k_xenos_decltype_d3dcolor, k_shader_pack_input_float, 4},
        {"ubyte4 as uint", k_xenos_decltype_ubyte4, k_shader_pack_input_uint, 4},
        {"ubyte4 as float", k_xenos_decltype_ubyte4, k_shader_pack_input_float, 4},
        {"byte4 as int", k_xenos_decltype_byte4, k_shader_pack_input_int, 4},
        {"byte4 as float", k_xenos_decltype_byte4, k_shader_pack_input_float, 4},
        {"ushort2n", k_xenos_decltype_ushort2n, k_shader_pack_input_float, 2},
        {"ushort4n", k_xenos_decltype_ushort4n, k_shader_pack_input_float, 4},
        {"short2n", k_xenos_decltype_short2n, k_shader_pack_input_float, 2},
        {"short4n", k_xenos_decltype_short4n, k_shader_pack_input_float, 4},
        {"ushort2 as uint", k_xenos_decltype_ushort2, k_shader_pack_input_uint, 2},
        {"ushort2 as float", k_xenos_decltype_ushort2, k_shader_pack_input_float, 2},
        {"ushort4 as uint", k_xenos_decltype_ushort4, k_shader_pack_input_uint, 4},
        {"ushort4 as float", k_xenos_decltype_ushort4, k_shader_pack_input_float, 4},
        {"short2 as int", k_xenos_decltype_short2, k_shader_pack_input_int, 2},
        {"short2 as float", k_xenos_decltype_short2, k_shader_pack_input_float, 2},
        {"short4 as int", k_xenos_decltype_short4, k_shader_pack_input_int, 4},
        {"short4 as float", k_xenos_decltype_short4, k_shader_pack_input_float, 4},
        {"udec4n", k_xenos_decltype_udec4n, k_shader_pack_input_float, 4},
        {"dec4n", k_xenos_decltype_dec4n, k_shader_pack_input_float, 4},
        {"udec3n", k_xenos_decltype_udec3n, k_shader_pack_input_float, 4},
        {"dec3n", k_xenos_decltype_dec3n, k_shader_pack_input_float, 4},
        {"udhen3n", k_xenos_decltype_udhen3n, k_shader_pack_input_float, 4},
        {"dhen3n", k_xenos_decltype_dhen3n, k_shader_pack_input_float, 4},
        {"uhend3n", k_xenos_decltype_uhend3n, k_shader_pack_input_float, 4},
        {"hend3n", k_xenos_decltype_hend3n, k_shader_pack_input_float, 4},
        {"uint1", k_xenos_decltype_uint1, k_shader_pack_input_uint, 1},
        {"uint2", k_xenos_decltype_uint2, k_shader_pack_input_uint, 2},
        {"uint4", k_xenos_decltype_uint4, k_shader_pack_input_uint, 4},
        {"int1", k_xenos_decltype_int1, k_shader_pack_input_int, 1},
        {"int2", k_xenos_decltype_int2, k_shader_pack_input_int, 2},
        {"int4", k_xenos_decltype_int4, k_shader_pack_input_int, 4},
        {"float4 truncated to float2", k_xenos_decltype_float4, k_shader_pack_input_float, 2},
        {"float2 expanded to float4", k_xenos_decltype_float2, k_shader_pack_input_float, 4},
        {"float1 expanded to float3", k_xenos_decltype_float1, k_shader_pack_input_float, 3},
        {"ubyte4 truncated to uint", k_xenos_decltype_ubyte4, k_shader_pack_input_uint, 1},
        {"ushort2 expanded to uint4", k_xenos_decltype_ushort2, k_shader_pack_input_uint, 4},
        {"short2 expanded to int4", k_xenos_decltype_short2, k_shader_pack_input_int, 4},
        {"dec3n truncated to float3", k_xenos_decltype_dec3n, k_shader_pack_input_float, 3},
    };
    for (const auto &format : formats)
        check_values(single_element_case(format.name, format.type, format.base_type, format.components));
}

void test_strides()
{
    for (const uint32_t stride : {0u, 8u, 16u, 20u, 23u, 64u}) {
        Case test = single_element_case("float3 with stride " + std::to_string(stride), k_xenos_decltype_float3,
                                        k_shader_pack_input_float, 3);
        test.strides[0] = stride;
        test.window.first_vertex = 3;
        check_values(test);
    }
}

void test_stride_zero_without_a_declared_size()
{
    Case test = single_element_case("float3 bound with stride 0", k_xenos_decltype_float3, k_shader_pack_input_float, 3);
    test.strides[0] = 0;
    test.reference.stream_size[0] = 0;
    const MetalPackVertexInput input = build(test);
    if (!expect(input.descriptor != nil, test.name + ": status " + std::to_string((uint32_t)input.status)))
        return;
    MTLVertexBufferLayoutDescriptor *layout = input.descriptor.layouts[k_metal_vertex_buffer_base];
    const NSUInteger extent = k_element_offset + 3 * sizeof(float);
    if (!expect(layout.stride == extent, test.name + ": the layout stride is the extent of the stream's elements, " +
                                             std::to_string(extent) + ", not " + std::to_string(layout.stride)))
        return;
    expect(layout.stepFunction == MTLVertexStepFunctionConstant, test.name + ": every vertex reads the same element");
    check_values(test);
}

void test_declaration_bounds()
{
    s_xenos_vertex_declaration declaration = declaration_of({texcoord(k_xenos_decltype_float2, 15)});
    expect(metal_pack_vertex_declaration_is_in_bounds(declaration), "an element of the last stream is in bounds");
    declaration.elements[0].stream = XENOS_VERTEX_MAX_STREAMS;
    expect(!metal_pack_vertex_declaration_is_in_bounds(declaration), "an element of a stream past the last is not");
    memset(&declaration, 0, sizeof(declaration));
    declaration.element_count = XENOS_VERTEX_MAX_ELEMENTS;
    expect(metal_pack_vertex_declaration_is_in_bounds(declaration), "as many elements as the declaration holds are");
    declaration.element_count = XENOS_VERTEX_MAX_ELEMENTS + 1;
    expect(!metal_pack_vertex_declaration_is_in_bounds(declaration), "one element more is not");
}

void test_missing_elements()
{
    Case test;
    test.name = "missing elements";
    test.reference = declaration_of({{0, 0, k_xenos_decltype_float3, 0, k_xenos_declusage_position, 0}});
    test.reads = {
        {{"POSITION0", 0, 3, k_shader_pack_input_float}, 0},
        {{"TEXCOORD5", 1, 4, k_shader_pack_input_float}, k_null},
        {{"NORMAL0", 2, 3, k_shader_pack_input_float}, k_null},
        {{"BLENDINDICES0", 4, 4, k_shader_pack_input_uint}, k_null},
        {{"TEXCOORD1", 7, 2, k_shader_pack_input_int}, k_null},
        {{"SV_POSITION", 30, 4, k_shader_pack_input_float}, k_null},
    };
    test.strides[0] = 12;
    test.window = {3, 2, 2};
    check_values(test);
    test.name = "missing elements beside stream 15";
    test.reference = declaration_of({{15, 0, k_xenos_decltype_float3, 0, k_xenos_declusage_position, 0}});
    test.strides[15] = 12;
    check_values(test);
}

void test_unread_streams()
{
    Case test;
    test.name = "unread stream";
    test.reference = declaration_of({texcoord(k_xenos_decltype_float2, 0, 0), texcoord(k_xenos_decltype_float2, 1, 1)});
    test.reads = {{{"TEXCOORD0", 0, 2, k_shader_pack_input_float}, 0}};
    test.strides[0] = 12;
    test.strides[1] = 40;
    check_values(test);
    const MetalPackVertexInput input = build(test);
    expect(input.descriptor != nil &&
               input.descriptor.layouts[k_metal_vertex_buffer_base + 1].stride == 0,
           "an unread stream has no layout");
}

Case decorator_case(const std::string &name)
{
    Case test;
    test.name = name;
    test.reference = table_declaration(k_shader_pack_vertex_decorator, 0, 0);
    test.reads = {
        {{"POSITION0", 0, 3, k_shader_pack_input_float}, 0}, {{"TEXCOORD0", 1, 2, k_shader_pack_input_float}, 1},
        {{"NORMAL0", 2, 3, k_shader_pack_input_float}, 2},   {{"TEXCOORD1", 3, 4, k_shader_pack_input_uint}, 3},
        {{"TEXCOORD2", 4, 4, k_shader_pack_input_float}, 4}, {{"TEXCOORD3", 5, 4, k_shader_pack_input_float}, 5},
    };
    test.vertex_type = k_shader_pack_vertex_decorator;
    test.strides[0] = 16;
    test.strides[1] = 16;
    test.window = {2, 1, 3};
    return test;
}

void test_instanced_streams()
{
    check_values(decorator_case("instanced decorator declaration"));
    Case derived = decorator_case("instanced decorator without a declaration");
    derived.passes_declaration = false;
    check_values(derived);
    Case still = decorator_case("instanced stream with stride 0");
    still.strides[1] = 0;
    check_values(still);
}

Case derived_case(const std::string &name, uint32_t entry_point, uint32_t lighting, uint32_t transfer)
{
    Case test;
    test.name = name;
    test.reference = table_declaration(k_shader_pack_vertex_rigid, lighting, transfer);
    test.passes_declaration = false;
    test.vertex_type = k_shader_pack_vertex_rigid;
    test.entry_point = entry_point;
    test.reads = {{{"POSITION0", 0, 3, k_shader_pack_input_float}, 0}};
    test.strides[0] = 24;
    return test;
}

void test_derived_declarations()
{
    Case ambient = derived_case("derived PRT ambient", k_shader_pack_entry_static_prt_ambient, 0, 1);
    ambient.reads.push_back({{"BLENDWEIGHT1", 1, 1, k_shader_pack_input_float}, 5});
    ambient.strides[2] = 4;
    check_values(ambient);
    Case linear = derived_case("derived PRT linear", k_shader_pack_entry_static_prt_linear, 0, 2);
    linear.reads.push_back({{"BLENDWEIGHT1", 1, 4, k_shader_pack_input_float}, 5});
    linear.strides[2] = 4;
    check_values(linear);
    Case quadratic = derived_case("derived PRT quadratic", k_shader_pack_entry_static_prt_quadratic, 0, 3);
    for (uint8_t i = 0; i < 3; i++) {
        const char *semantics[] = {"BLENDWEIGHT1", "BLENDWEIGHT2", "BLENDWEIGHT3"};
        quadratic.reads.push_back({{semantics[i], 1u + i, 3, k_shader_pack_input_float}, 5u + i});
    }
    quadratic.strides[2] = 12;
    check_values(quadratic);
    Case per_pixel = derived_case("derived per-pixel lightmap", k_shader_pack_entry_static_per_pixel, 2, 0);
    per_pixel.reads.push_back({{"TEXCOORD1", 1, 2, k_shader_pack_input_float}, 5});
    per_pixel.strides[4] = 4;
    check_values(per_pixel);
    Case per_vertex = derived_case("derived per-vertex lighting", k_shader_pack_entry_static_per_vertex, 3, 0);
    per_vertex.reads.push_back({{"TEXCOORD7", 1, 4, k_shader_pack_input_float}, 9});
    per_vertex.strides[4] = 20;
    check_values(per_vertex);
    Case particle = derived_case("derived particle without elements", k_shader_pack_entry_default, 0, 0);
    particle.reference = table_declaration(k_shader_pack_vertex_particle, 0, 0);
    particle.vertex_type = k_shader_pack_vertex_particle;
    particle.reads = {{{"POSITION0", 0, 4, k_shader_pack_input_float}, k_null}};
    check_values(particle);
}

void check_refused(const Case &test, MetalPackVertexStatus status, uint32_t failed_input)
{
    const MetalPackVertexInput input = build(test);
    expect(input.status == status && input.failed_input == failed_input && input.descriptor == nil,
           test.name + ": status " + std::to_string((uint32_t)input.status) + ", input " +
               std::to_string(input.failed_input));
}

Case second_input_case(const std::string &name, uint32_t type, uint32_t base_type)
{
    Case test;
    test.name = name;
    test.reference = declaration_of({texcoord(k_xenos_decltype_float2, 0, 0), texcoord(type, 1, 1)});
    test.reads = {{{"TEXCOORD0", 0, 2, k_shader_pack_input_float}, 0}, {{"TEXCOORD1", 1, 4, base_type}, 1}};
    test.strides[0] = test.strides[1] = 32;
    return test;
}

void test_refused_formats()
{
    check_refused(second_input_case("dec4 has no scaled 10-10-10-2", k_xenos_decltype_dec4, k_shader_pack_input_float),
                  MetalPackVertexStatus::unsupported_format, 1);
    check_refused(second_input_case("udec3 has no scaled 10-10-10-2", k_xenos_decltype_udec3, k_shader_pack_input_float),
                  MetalPackVertexStatus::unsupported_format, 1);
    check_refused(second_input_case("udec4 has no integer 10-10-10-2", k_xenos_decltype_udec4, k_shader_pack_input_uint),
                  MetalPackVertexStatus::unsupported_format, 1);
    check_refused(second_input_case("int4 as float needs a conversion", k_xenos_decltype_int4, k_shader_pack_input_float),
                  MetalPackVertexStatus::unconverted_int32, 1);
    check_refused(second_input_case("float2 as uint", k_xenos_decltype_float2, k_shader_pack_input_uint),
                  MetalPackVertexStatus::type_mismatch, 1);
}

void test_refused_layouts()
{
    Case far = single_element_case("location 31", k_xenos_decltype_float2, k_shader_pack_input_float, 2);
    far.reads[0].input.location = 31;
    check_refused(far, MetalPackVertexStatus::location_out_of_range, 0);
    Case crowded = single_element_case("33 inputs", k_xenos_decltype_float2, k_shader_pack_input_float, 2);
    crowded.reads.resize(XENOS_VERTEX_MAX_ATTRIBUTES + 1, crowded.reads[0]);
    check_refused(crowded, MetalPackVertexStatus::too_many_inputs, 0);
    std::vector<s_xenos_d3d_vertex_element> every_stream;
    for (uint16_t s = 0; s < XENOS_VERTEX_MAX_STREAMS; s++)
        every_stream.push_back(texcoord(k_xenos_decltype_float2, s, (uint8_t)s));
    Case full = single_element_case("no stream left for the null buffer", k_xenos_decltype_float2,
                                    k_shader_pack_input_float, 2);
    full.reference = declaration_of(every_stream);
    static const char *semantics[] = {"TEXCOORD0",  "TEXCOORD1",  "TEXCOORD2",  "TEXCOORD3", "TEXCOORD4",  "TEXCOORD5",
                                      "TEXCOORD6",  "TEXCOORD7",  "TEXCOORD8",  "TEXCOORD9", "TEXCOORD10", "TEXCOORD11",
                                      "TEXCOORD12", "TEXCOORD13", "TEXCOORD14", "TEXCOORD15"};
    full.reads.clear();
    for (uint32_t s = 0; s < XENOS_VERTEX_MAX_STREAMS; s++)
        full.reads.push_back({{semantics[s], s, 2, k_shader_pack_input_float}, s});
    full.reads.push_back({{"NORMAL0", 16, 3, k_shader_pack_input_float}, k_null});
    check_refused(full, MetalPackVertexStatus::no_free_binding, 0);
    s_xenos_vertex_declaration unknown;
    expect(!metal_pack_vertex_declaration(k_shader_pack_vertex_type_count, k_shader_pack_entry_default, &unknown),
           "an unknown vertex type chooses no declaration");
}

}

int main()
{
    @autoreleasepool {
        g_device = MTLCreateSystemDefaultDevice();
        g_queue = [g_device newCommandQueue];
        test_formats();
        test_strides();
        test_stride_zero_without_a_declared_size();
        test_declaration_bounds();
        test_missing_elements();
        test_unread_streams();
        test_instanced_streams();
        test_derived_declarations();
        test_refused_formats();
        test_refused_layouts();
        printf("%u checks, %u failures\n", g_checks, g_failures);
        return g_failures == 0 ? 0 : 1;
    }
}
