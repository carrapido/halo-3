#include <stddef.h>
#include <stdlib.h>

#include <array>

#include "synthetic_pack.h"
#include "tessellation_picture.h"

extern "C" int port_window_is_focused(void) { return 1; }

namespace {

constexpr uint32_t k_buffer_bytes = 1u << 16, k_first_patch = 2, k_drawn_patches = 3;
constexpr uint32_t k_endian_none = 0, k_endian_8in32 = 2;
constexpr float k_minimum = 2.0f, k_maximum = 16.0f;

struct Modules {
    uint32_t tess_vertex, tess_control, tess_evaluation, fragment;
};

struct Case {
    const char *name;
    std::array<float, 3> levels;
    std::array<uint32_t, 3> segments;
    uint32_t endian;
};

Checks g_checks;
Canvas g_canvas;
s_shader_pack *g_pack;
s_gpu_backend *g_gpu;
s_gpu_buffer *g_system, *g_factors;

const char k_evaluation_msl[] = R"(
#include <metal_stdlib>
using namespace metal;

struct @_out
{
    float4 weights [[user(locn0)]];
    float4 squares [[user(locn1)]];
    float4 gl_Position [[position]];
};

[[ patch(triangle, 0) ]] vertex @_out @(float3 gl_TessCoord [[position_in_patch]], uint gl_PrimitiveID [[patch_id]])
{
    const uint first = gl_PrimitiveID, second = (first + 1) % 3, opposite = (first + 2) % 3;
    const float left = -0.9 + 0.6 * float(gl_PrimitiveID), right = left + 0.55, far_away = 40.0;
    const float2 position = float2(right, -0.9) * gl_TessCoord[first] + float2(left, -0.9) * gl_TessCoord[second] +
                            float2(left, far_away) * gl_TessCoord[opposite];
    @_out out = {};
    out.weights = float4(gl_TessCoord, float(gl_PrimitiveID));
    out.squares = float4(gl_TessCoord * gl_TessCoord, 0.0);
    out.gl_Position = float4(position, 0.5, 1.0);
    return out;
}
)";

const char k_fragment_msl[] = R"(
#include <metal_stdlib>
using namespace metal;

struct @_out
{
    float4 weights [[color(0)]];
    float4 squares [[color(1)]];
};

struct @_in
{
    float4 weights [[user(locn0)]];
    float4 squares [[user(locn1)]];
};

fragment @_out @(@_in in [[stage_in]])
{
    @_out out = {};
    out.weights = in.weights;
    out.squares = in.squares;
    return out;
}
)";

void test_case(s_gpu_pipeline *front, s_gpu_pipeline *back, gpu_bind_layout constants, const Case &wanted);

Modules open_pack(const std::string &work)
{
    SyntheticPack pack;
    const Modules modules = {pack.add_module(k_model_vertex, ""), pack.add_module(k_model_tess_control, ""),
                             pack.add_module(k_model_tess_evaluation, k_evaluation_msl),
                             pack.add_module(k_model_fragment, k_fragment_msl)};
    const std::string archive = work + "/xenos.msl.pack";
    g_checks.expect(write_file(archive, pack.msl_archive()), "the archive is written");
    setenv("HALO3_METAL_MSL_ARCHIVE", archive.c_str(), 1);
    const Bytes file = pack.version_3(modules.tess_vertex, modules.tess_control);
    g_pack = shader_pack_open_memory(file.data(), file.size());
    g_checks.expect(g_pack != nullptr, std::string("the pack opens ") + shader_pack_last_error());
    return modules;
}

void print_log(void *, const char *text) { printf("%s", text); }

bool open_backend()
{
    s_gpu_backend_create_info info = {};
    info.device_index = -1;
    info.log = print_log;
    info.xenos_features = 1;
    info.shader_abi = XE_ABI_VERSION;
    if (!g_checks.expect(metal_gpu_backend_create(&info, &g_gpu) == k_gpu_ok, "the backend is made"))
        return false;
    g_canvas.make(g_gpu);
    g_system = gpu_buffer_create(g_gpu, k_buffer_bytes, k_gpu_buffer_uniform, k_gpu_memory_upload);
    g_factors = gpu_buffer_create(g_gpu, k_buffer_bytes, k_gpu_buffer_index, k_gpu_memory_upload);
    return true;
}

s_gpu_pipeline *make_pipeline(const Modules &modules, gpu_pipeline_layout layout, uint32_t cull_mode)
{
    const auto module = [](uint32_t index) { return gpu_pack_xenos_module(g_gpu, g_pack, index); };
    const s_gpu_shader_stage stages[] = {{k_gpu_stage_tess_control, module(modules.tess_control), nullptr},
                                         {k_gpu_stage_tess_eval, module(modules.tess_evaluation), nullptr},
                                         {k_gpu_stage_fragment, module(modules.fragment), nullptr}};
    s_gpu_graphics_state state;
    gpu_graphics_state_default(&state, k_picture_format, k_gpu_format_undefined);
    state.topology = k_gpu_topology_patch_list;
    state.cull_mode = cull_mode;
    state.color_attachment_count = k_picture_targets;
    for (uint32_t i = 1; i < k_picture_targets; i++) {
        state.color_formats[i] = state.color_formats[0];
        state.blend[i] = state.blend[0];
    }
    s_gpu_pipeline *pipeline = gpu_graphics_pipeline_create_stages(g_gpu, stages, 3, layout, &state, 3);
    g_checks.expect(pipeline != nullptr, "a tessellated pipeline");
    return pipeline;
}

void write_inputs(const Case &wanted)
{
    xe_system *system = (xe_system *)gpu_buffer_mapped(g_gpu, g_system);
    *system = {};
    system->tessellation[0] = k_minimum;
    system->tessellation[1] = k_maximum;
    memcpy(&system->tessellation[2], &wanted.endian, sizeof(wanted.endian));
    uint32_t *factors = (uint32_t *)gpu_buffer_mapped(g_gpu, g_factors) + 3 * k_first_patch;
    for (uint32_t i = 0; i < 3 * k_drawn_patches; i++) {
        uint32_t bits;
        memcpy(&bits, &wanted.levels[i % 3], sizeof(bits));
        factors[i] = wanted.endian == k_endian_8in32 ? __builtin_bswap32(bits) : bits;
    }
}

Picture picture_of(s_gpu_pipeline *pipeline, gpu_bind_layout constants)
{
    s_gpu_clear clear = {};
    clear.flags = k_gpu_clear_color;
    clear.color_mask = (1u << k_picture_targets) - 1;
    for (float &component : clear.color)
        component = k_no_color;
    gpu_frame_begin(g_gpu);
    gpu_cmd_begin_rendering(g_gpu, g_canvas.images, k_picture_targets, nullptr, &clear);
    gpu_cmd_set_viewport(g_gpu, 0, 0, k_picture_size, k_picture_size, 0, 1);
    gpu_cmd_set_scissor(g_gpu, 0, 0, k_picture_size, k_picture_size);
    const gpu_bind_group group = gpu_bind_group_allocate(g_gpu, constants, k_gpu_bind_frame);
    gpu_bind_write_buffer(g_gpu, group, XE_BINDING_SYSTEM, 0, k_gpu_binding_uniform_buffer, g_system, 0,
                          sizeof(xe_system));
    gpu_cmd_bind_pipeline(g_gpu, pipeline);
    gpu_cmd_bind_group(g_gpu, pipeline, XE_SET_CONSTANTS, group);
    gpu_cmd_bind_index_buffer(g_gpu, g_factors, 0, k_gpu_index_uint32);
    gpu_cmd_draw_indexed(g_gpu, 3 * k_drawn_patches, 1, 3 * k_first_patch, 0, 0);
    gpu_cmd_end_rendering(g_gpu);
    g_canvas.copy_out(g_gpu);
    gpu_frame_end(g_gpu, 1);
    gpu_wait_idle(g_gpu);
    return g_canvas.read(g_gpu);
}

uint32_t checksum_of(const Picture &picture)
{
    uLong checksum = crc32(0, nullptr, 0);
    for (const std::vector<Texel> &target : picture.target)
        checksum = crc32(checksum, (const Bytef *)target.data(), (uInt)(target.size() * sizeof(Texel)));
    return (uint32_t)checksum;
}

void test_case(s_gpu_pipeline *front, s_gpu_pipeline *back, gpu_bind_layout constants, const Case &wanted)
{
    write_inputs(wanted);
    const Picture picture = picture_of(front, constants);
    printf("     %s: picture %08x\n", wanted.name, checksum_of(picture));
    g_checks.expect(picture.covered() != 0 && picture_of(back, constants).covered() == 0,
                    std::string(wanted.name) + ": only the front face is drawn");
    for (uint32_t edge = 0; edge < 3; edge++) {
        const uint32_t segments = segments_along(picture, edge);
        g_checks.expect(segments == wanted.segments[edge],
                        std::string(wanted.name) + ": edge " + std::to_string(edge) + " has " +
                            std::to_string(segments) + " segments of " + std::to_string(wanted.segments[edge]));
    }
}

void run(const std::string &work)
{
    const Modules modules = open_pack(work);
    s_gpu_xenos_layout layout = {};
    if (!open_backend() || !g_checks.expect(gpu_xenos_layout(g_gpu, g_pack, &layout) != 0, "the Xenos layout"))
        return;
    s_gpu_pipeline *front = make_pipeline(modules, layout.layout, k_gpu_cull_back);
    s_gpu_pipeline *back = make_pipeline(modules, layout.layout, k_gpu_cull_front);
    if (front == nullptr || back == nullptr)
        return;
    const Case cases[] = {
        {"one is added to each level", {1, 3, 7}, {2, 4, 8}, k_endian_none},
        {"each level keeps its edge", {7, 1, 3}, {8, 2, 4}, k_endian_none},
        {"guest byte order", {3, 7, 1}, {4, 8, 2}, k_endian_8in32},
        {"levels are clamped", {-5, 3, 3}, {2, 4, 4}, k_endian_none},
        {"no number takes the minimum", {NAN, 3, 7}, {2, 4, 8}, k_endian_none},
    };
    for (const Case &wanted : cases)
        test_case(front, back, layout.constants, wanted);
    gpu_wait_idle(g_gpu);
    gpu_backend_destroy(g_gpu);
}

}

int main(int, char **argv)
{
    setvbuf(stdout, nullptr, _IOLBF, 0);
    run(argv[1]);
    return g_checks.exit_code();
}
