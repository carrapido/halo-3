#include "../../sdk/d3d/gpu_device.cpp"

#include <array>
#include <pthread.h>
#include <random>
#include <stdlib.h>
#include <unistd.h>

#include "synthetic_pack.h"
#include "tessellation_picture.h"

extern "C" {
void port_write_error(const char *text) { fputs(text, stdout); }
unsigned long port_config_revision(void) { return 0; }
unsigned int PORT_MS_ABI port_config_anisotropy(void) { return 0; }
uint32_t PORT_MS_ABI GetCurrentThreadId(void) { return 1; }
int port_window_is_focused(void) { return 1; }
}

namespace {

constexpr uint32_t k_entry = k_shader_pack_entry_static_per_pixel, k_ring_bytes = 32u << 20;
constexpr uint32_t k_mesh_floats = 13, k_surface_floats = 6, k_corner_floats = k_mesh_floats + k_surface_floats;
constexpr uint32_t k_height_scale = k_corner_floats - 1;
constexpr uint32_t k_cull_front = 2, k_cull_back = 6;
constexpr float k_minimum_level = 1.0f, k_maximum_level = 15.0f, k_affine_tolerance = 0.002f;
constexpr const char *k_plain = "shaders\\water_templates\\_plain";

enum class Tessellator { cpu, gpu };

struct Corner {
    float value[k_corner_floats];
};

struct Patch {
    Corner corner[3];
    float level[3];
};

using Water = std::vector<Patch>;

struct Look {
    const char *shader = k_plain;
    bool shows_weights = false;
    uint32_t cull_mode = 0;
};

struct Template {
    const char *name;
    std::vector<uint32_t> hull_modes;
    std::string domain;
    const char *refusal;
};

struct ShaderObjects {
    int vertex, attributes_pixel, weights_pixel;
};

Checks g_checks;
Canvas g_canvas;
s_target_entry g_target_entries[k_picture_targets];
s_gpu_backend_ops g_watched_ops;
void (*g_backend_draw)(s_gpu_backend *, uint32_t, uint32_t, uint32_t, uint32_t);
uint32_t g_patches_drawn;
void (*g_backend_bind_stream)(s_gpu_backend *, uint32_t, const s_gpu_buffer *, uint32_t, uint32_t);

struct BoundPatches {
    const s_gpu_buffer *buffer;
    uint32_t offset, stride;
};

BoundPatches g_bound_patches;
bool g_moves_patches;
uint32_t g_bytes_past_the_end;
std::vector<std::string> g_log;
std::map<std::string, ShaderObjects> g_shader_objects;
std::mt19937 g_random(20261225);

const char k_surface_msl[] = R"(
#include <metal_stdlib>
using namespace metal;

struct @_out
{
    float4 texcoord_lightmap [[user(locn0)]];
    float4 tangent_binormal [[user(locn1)]];
    float4 binormal_local [[user(locn2)]];
    float4 local_base [[user(locn3)]];
    float4 weights_height [[user(locn4)]];
    float4 squares [[user(locn5)]];
    float4 gl_Position [[position, invariant]];
};

struct Corners { float f[57]; };

static float mixed(thread const Corners &c, uint first, uint step, uint i, float3 w)
{
    return c.f[first + i] * w.x + c.f[first + step + i] * w.y + c.f[first + 2 * step + i] * w.z;
}

static @_out surface(thread const Corners &c, float3 w)
{
    float v[19];
    for (uint i = 0; i < 13; i++)
        v[i] = mixed(c, 0, 13, i, w);
    for (uint i = 0; i < 6; i++)
        v[13 + i] = mixed(c, 39, 6, i, w);
    const float height = v[18] * sin(9.0 * v[0]) * cos(7.0 * v[1]);
    @_out out = {};
    out.texcoord_lightmap = float4(v[3], v[4], v[11], v[12]);
    out.tangent_binormal = float4(v[5], v[6], v[7], v[8]);
    out.binormal_local = float4(v[9], v[10], v[13], v[14]);
    out.local_base = float4(v[15], v[16], v[17], v[18]);
    out.weights_height = float4(w, height);
    out.squares = float4(w * w, 0.0);
    out.gl_Position = float4(v[0], v[1] + height, 0.5, 1.0);
    return out;
}

static void put(thread Corners &c, uint at, float4 value, uint count)
{
    for (uint i = 0; i < count; i++)
        c.f[at + i] = value[i];
}

#define CORNERS_OF(c, in) \
    put(c, 0, in.in_var_POSITION0, 4); put(c, 4, in.in_var_POSITION1, 4); put(c, 8, in.in_var_POSITION2, 4); \
    put(c, 12, in.in_var_POSITION3, 4); put(c, 16, in.in_var_POSITION4, 4); put(c, 20, in.in_var_POSITION5, 4); \
    put(c, 24, in.in_var_POSITION6, 4); put(c, 28, in.in_var_POSITION7, 4); put(c, 32, in.in_var_TEXCOORD0, 4); \
    put(c, 36, float4(in.in_var_TEXCOORD1, 0.0), 3); put(c, 39, in.in_var_NORMAL0, 4); \
    put(c, 43, in.in_var_NORMAL1, 4); put(c, 47, in.in_var_NORMAL2, 4); put(c, 51, in.in_var_NORMAL3, 4); \
    put(c, 55, float4(in.in_var_NORMAL4, 0.0, 0.0), 2)
)";

const char k_grid_vertex_msl[] = R"(
struct @_in
{
    float4 in_var_POSITION0 [[attribute(0)]];
    float4 in_var_POSITION1 [[attribute(1)]];
    float4 in_var_POSITION2 [[attribute(2)]];
    float4 in_var_POSITION3 [[attribute(3)]];
    float4 in_var_POSITION4 [[attribute(4)]];
    float4 in_var_POSITION5 [[attribute(5)]];
    float4 in_var_POSITION6 [[attribute(6)]];
    float4 in_var_POSITION7 [[attribute(7)]];
    float4 in_var_TEXCOORD0 [[attribute(8)]];
    float3 in_var_TEXCOORD1 [[attribute(9)]];
    float4 in_var_NORMAL0 [[attribute(10)]];
    float4 in_var_NORMAL1 [[attribute(11)]];
    float4 in_var_NORMAL2 [[attribute(12)]];
    float4 in_var_NORMAL3 [[attribute(13)]];
    float2 in_var_NORMAL4 [[attribute(14)]];
    float3 in_var_TEXCOORD2 [[attribute(15)]];
};

vertex @_out @(@_in in [[stage_in]])
{
    Corners c;
    CORNERS_OF(c, in);
    return surface(c, in.in_var_TEXCOORD2.zyx);
}
)";

const char k_domain_msl[] = R"(
struct @_in
{
    float4 in_var_NORMAL0 [[attribute(0)]];
    float4 in_var_NORMAL1 [[attribute(1)]];
    float4 in_var_NORMAL2 [[attribute(2)]];
    float4 in_var_NORMAL3 [[attribute(3)]];
    float2 in_var_NORMAL4 [[attribute(4)]];
    float4 in_var_POSITION0 [[attribute(5)]];
    float4 in_var_POSITION1 [[attribute(6)]];
    float4 in_var_POSITION2 [[attribute(7)]];
    float4 in_var_POSITION3 [[attribute(8)]];
    float4 in_var_POSITION4 [[attribute(9)]];
    float4 in_var_POSITION5 [[attribute(10)]];
    float4 in_var_POSITION6 [[attribute(11)]];
    float4 in_var_POSITION7 [[attribute(12)]];
    float4 in_var_TEXCOORD0 [[attribute(13)]];
    float3 in_var_TEXCOORD1 [[attribute(14)]];
};

struct @_patchIn
{
    patch_control_point<@_in> gl_in;
};

[[ patch(triangle, 0) ]] vertex @_out @(@_patchIn patchIn [[stage_in]], float3 gl_TessCoord [[position_in_patch]])
{
    Corners c;
    CORNERS_OF(c, patchIn.gl_in[0u]);
    return surface(c, gl_TessCoord);
}
)";

const char k_fragment_msl[] = R"(
#include <metal_stdlib>
using namespace metal;

struct @_out
{
    float4 out_var_SV_Target0 [[color(0)]];
    float4 out_var_SV_Target1 [[color(1)]];
    float4 out_var_SV_Target2 [[color(2)]];
    float4 out_var_SV_Target3 [[color(3)]];
};

struct @_in
{
    float4 a [[user(locnA)]];
    float4 b [[user(locnB)]];
    float4 c [[user(locnC)]];
    float4 d [[user(locnD)]];
};

fragment @_out @(@_in in [[stage_in]])
{
    @_out out = {};
    out.out_var_SV_Target0 = in.a;
    out.out_var_SV_Target1 = in.b;
    out.out_var_SV_Target2 = in.c;
    out.out_var_SV_Target3 = in.d;
    return out;
}
)";

const s_xenos_d3d_vertex_element k_water_elements[] = {
    {0, 0, (uint32_t)k_xenos_decltype_float3, 0, k_xenos_declusage_position, 0},
    {0, 12, (uint32_t)k_xenos_decltype_float2, 0, k_xenos_declusage_texcoord, 0},
    {0, 20, (uint32_t)k_xenos_decltype_float3, 0, k_xenos_declusage_tangent, 0},
    {0, 32, (uint32_t)k_xenos_decltype_float3, 0, k_xenos_declusage_binormal, 0},
    {0, 44, (uint32_t)k_xenos_decltype_float2, 0, k_xenos_declusage_texcoord, 1},
    {1, 0, (uint32_t)k_xenos_decltype_float2, 0, k_xenos_declusage_color, 0},
    {1, 8, (uint32_t)k_xenos_decltype_float2, 0, k_xenos_declusage_color, 1},
    {1, 16, (uint32_t)k_xenos_decltype_float2, 0, k_xenos_declusage_color, 2},
    {2, 0, (uint32_t)k_xenos_decltype_float3, 0, k_xenos_declusage_position, 1},
    {2, 12, (uint32_t)k_xenos_decltype_float3, 0, k_xenos_declusage_position, 3},
    {0xff, 0, (uint32_t)k_xenos_decltype_unused, 0, 0, 0},
};

int run(const std::string &mode, const std::string &work);
void open_synthetic_pack(const std::string &work);
void start_frontend();
void test_patches_look_like_the_grid();
void test_every_patch_gets_its_own_data();
void test_winding();
void test_edge_factors();
void test_displaced_surface();
void test_shared_edges();
void test_draws_share_a_pass();
void test_factors_outside_their_stream_are_not_drawn();
void test_refused_patches_are_drawn_by_the_cpu();
void test_pending_patches_are_drawn_by_the_cpu();
void test_tessellation_can_be_turned_off();
void test_the_switch_is_read_once();
void test_the_cpu_tessellates_unless_asked();
int run_with_pack(const std::string &path);

int run(const std::string &mode, const std::string &work)
{
    open_synthetic_pack(work);
    start_frontend();
    if (mode == "ready") {
        test_patches_look_like_the_grid();
        test_every_patch_gets_its_own_data();
        test_winding();
        test_edge_factors();
        test_displaced_surface();
        test_shared_edges();
        test_draws_share_a_pass();
        test_factors_outside_their_stream_are_not_drawn();
        test_refused_patches_are_drawn_by_the_cpu();
    } else if (mode == "pending") {
        test_pending_patches_are_drawn_by_the_cpu();
    } else if (mode == "disabled") {
        test_tessellation_can_be_turned_off();
    } else if (mode == "changed") {
        test_the_switch_is_read_once();
    } else if (mode == "unasked") {
        test_the_cpu_tessellates_unless_asked();
    } else {
        g_checks.expect(false, "a known mode, not " + mode);
    }
    gpu_wait_idle(g_gpu);
    gpu_backend_destroy(g_gpu);
    return g_checks.exit_code();
}

std::vector<uint32_t> hull_modes(uint32_t domain, uint32_t spacing, uint32_t order, uint32_t vertices)
{
    constexpr uint32_t k_execution_mode = 3u << 16 | 16u, k_execution_mode_with_operand = 4u << 16 | 16u;
    constexpr uint32_t k_hull = 1, k_output_vertices = 26;
    return {k_execution_mode, k_hull, domain, k_execution_mode, k_hull, spacing, k_execution_mode, k_hull, order,
            k_execution_mode_with_operand, k_hull, k_output_vertices, vertices};
}

std::string replaced(std::string text, const std::string &from, const std::string &to)
{
    const size_t at = text.find(from);
    return at == std::string::npos ? text : text.replace(at, from.size(), to);
}

std::vector<Template> water_templates()
{
    constexpr uint32_t k_fractional_even = 2, k_fractional_odd = 3, k_cw = 4, k_ccw = 5, k_triangles = 22, k_quads = 24;
    const std::string domain = std::string(k_surface_msl) + k_domain_msl;
    const std::vector<uint32_t> modes = hull_modes(k_triangles, k_fractional_even, k_cw, 1);
    const char *const k_other_modes = "a hull stage of other execution modes";
    return {
        {k_plain, modes, domain, nullptr},
        {"shaders\\water_templates\\_no_domain", modes, "", "a module without an MSL source in the archive"},
        {"shaders\\water_templates\\_odd_spacing", hull_modes(k_triangles, k_fractional_odd, k_cw, 1), domain,
         k_other_modes},
        {"shaders\\water_templates\\_other_order", hull_modes(k_triangles, k_fractional_even, k_ccw, 1), domain,
         k_other_modes},
        {"shaders\\water_templates\\_quads", hull_modes(k_quads, k_fractional_even, k_cw, 1), domain, k_other_modes},
        {"shaders\\water_templates\\_three_points", hull_modes(k_triangles, k_fractional_even, k_cw, 3), domain,
         k_other_modes},
        {"shaders\\water_templates\\_unknown_input", modes,
         replaced(domain, "    float3 in_var_TEXCOORD1 [[attribute(14)]];",
                  "    float3 in_var_TEXCOORD1 [[attribute(14)]];\n    float4 in_var_TEXCOORD7 [[attribute(15)]];"),
         "a domain input the hull stage does not pass on"},
        {"shaders\\water_templates\\_broken", modes, replaced(domain, "surface(c, gl_TessCoord)", "surface(c)"),
         "program_source"},
    };
}

std::vector<s_shader_pack_input> grid_inputs()
{
    constexpr uint32_t k_float = k_shader_pack_input_float;
    return {{"POSITION0", 0, 4, k_float}, {"POSITION1", 1, 4, k_float}, {"POSITION2", 2, 4, k_float},
            {"POSITION3", 3, 4, k_float}, {"POSITION4", 4, 4, k_float}, {"POSITION5", 5, 4, k_float},
            {"POSITION6", 6, 4, k_float}, {"POSITION7", 7, 4, k_float}, {"TEXCOORD0", 8, 4, k_float},
            {"TEXCOORD1", 9, 3, k_float}, {"NORMAL0", 10, 4, k_float},  {"NORMAL1", 11, 4, k_float},
            {"NORMAL2", 12, 4, k_float},  {"NORMAL3", 13, 4, k_float},  {"NORMAL4", 14, 2, k_float},
            {"TEXCOORD2", 15, 3, k_float}};
}

std::string fragment_reading(uint32_t a, uint32_t b, uint32_t c, uint32_t d)
{
    std::string text = k_fragment_msl;
    text = replaced(text, "locnA", "locn" + std::to_string(a));
    text = replaced(text, "locnB", "locn" + std::to_string(b));
    text = replaced(text, "locnC", "locn" + std::to_string(c));
    return replaced(text, "locnD", "locn" + std::to_string(d));
}

std::string weights_name(const char *name) { return std::string(name) + "_weights"; }

SyntheticPack synthetic_water_pack()
{
    constexpr uint32_t k_template = k_shader_pack_kind_template, k_patch = k_shader_pack_kind_water_patch;
    constexpr uint32_t k_vertex = k_shader_pack_stage_vertex, k_pixel = k_shader_pack_stage_pixel;
    constexpr uint32_t k_water = k_shader_pack_vertex_water;
    SyntheticPack pack;
    const uint32_t grid = pack.add_module(k_model_vertex, std::string(k_surface_msl) + k_grid_vertex_msl);
    const uint32_t patch_vertex = pack.add_module(k_model_vertex, "");
    const uint32_t attributes = pack.add_module(k_model_fragment, fragment_reading(0, 1, 2, 3));
    const uint32_t weights = pack.add_module(k_model_fragment, fragment_reading(4, 5, 0, 1));
    for (const Template &water : water_templates()) {
        const uint32_t hull = pack.add_module(k_model_tess_control, "", water.hull_modes);
        const uint32_t domain = pack.add_module(k_model_tess_evaluation, water.domain);
        pack.add_shader({k_template, k_vertex, k_entry, k_water, water.name, grid, grid_inputs()});
        pack.add_shader({k_template, k_pixel, k_entry, k_water, water.name, attributes, {}});
        pack.add_shader({k_template, k_pixel, k_entry, k_water, weights_name(water.name), weights, {}});
        pack.add_shader({k_patch, k_vertex, k_entry, k_water, water.name, patch_vertex, grid_inputs()});
        pack.add_shader({k_patch, k_shader_pack_stage_hull, k_entry, k_water, water.name, hull, {}});
        pack.add_shader({k_patch, k_shader_pack_stage_domain, k_entry, k_water, water.name, domain, {}});
    }
    return pack;
}

void keep_log(void *, const char *text)
{
    static pthread_mutex_t s_lock = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&s_lock);
    g_log.push_back(text);
    printf("%s", text);
    pthread_mutex_unlock(&s_lock);
}

void open_synthetic_pack(const std::string &work)
{
    const SyntheticPack pack = synthetic_water_pack();
    const std::string archive = work + "/water.msl.pack";
    g_checks.expect(write_file(archive, pack.msl_archive()), "the archive is written");
    setenv("HALO3_METAL_MSL_ARCHIVE", archive.c_str(), 1);
    const Bytes file = pack.version_2();
    g_pack = shader_pack_open_memory(file.data(), file.size());
    g_checks.expect(g_pack != nullptr, std::string("the pack opens ") + shader_pack_last_error());
}

void register_shader(const void *object, uint32_t stage, const std::string &name)
{
    const uint32_t index = g_shaders.count;
    s_shader_entry &entry = g_shaders.push()->slots[0];
    entry.object = object;
    entry.stage = stage == k_shader_pack_stage_vertex ? PORT_GPU_STAGE_VERTEX : PORT_GPU_STAGE_PIXEL;
    entry.microcode = entry.xenos = SHADER_PACK_NOT_FOUND;
    entry.shader_index = shader_pack_find(g_pack, k_shader_pack_kind_template, name.c_str(), k_entry, stage,
                                          k_shader_pack_vertex_water);
    g_checks.expect(entry.shader_index != SHADER_PACK_NOT_FOUND, "the pack has " + name);
    map_set(&g_shader_index, key_of(object), index);
}

void register_shaders()
{
    for (const Template &water : water_templates()) {
        const ShaderObjects &objects = g_shader_objects[water.name];
        register_shader(&objects.vertex, k_shader_pack_stage_vertex, water.name);
        register_shader(&objects.attributes_pixel, k_shader_pack_stage_pixel, water.name);
        register_shader(&objects.weights_pixel, k_shader_pack_stage_pixel, weights_name(water.name));
    }
}

void note_stream(s_gpu_backend *gpu, uint32_t stream, const s_gpu_buffer *buffer, uint32_t offset, uint32_t stride)
{
    if (stream == 0)
        g_bound_patches = {buffer, offset, stride};
    g_backend_bind_stream(gpu, stream, buffer, offset, stride);
}

void move_patches_to_the_end(s_gpu_backend *gpu, uint32_t patches)
{
    const uint32_t bytes = patches * g_bound_patches.stride;
    const uint32_t offset = k_ring_bytes - bytes + g_bytes_past_the_end;
    uint8_t *mapped = (uint8_t *)gpu_buffer_mapped(gpu, const_cast<s_gpu_buffer *>(g_bound_patches.buffer));
    memmove(mapped + offset, mapped + g_bound_patches.offset, bytes - g_bytes_past_the_end);
    g_backend_bind_stream(gpu, 0, g_bound_patches.buffer, offset, g_bound_patches.stride);
}

void count_draw(s_gpu_backend *gpu, uint32_t vertices, uint32_t instances, uint32_t first, uint32_t first_instance)
{
    g_patches_drawn += vertices;
    if (g_moves_patches)
        move_patches_to_the_end(gpu, vertices);
    g_backend_draw(gpu, vertices, instances, first, first_instance);
}

void watch_draws()
{
    g_watched_ops = *g_gpu->ops;
    g_backend_draw = g_watched_ops.cmd_draw;
    g_watched_ops.cmd_draw = count_draw;
    g_backend_bind_stream = g_watched_ops.cmd_bind_vertex_buffer;
    g_watched_ops.cmd_bind_vertex_buffer = note_stream;
    g_gpu->ops = &g_watched_ops;
}

void make_rings()
{
    g_ring_size = k_ring_bytes;
    g_ring_headroom = 0;
    for (uint32_t i = 0; i < gpu_caps(g_gpu)->frames_in_flight; i++) {
        g_rings[i].buffer = gpu_buffer_create(g_gpu, k_ring_bytes,
                                              k_gpu_buffer_vertex | k_gpu_buffer_index | k_gpu_buffer_uniform,
                                              k_gpu_memory_upload);
        g_rings[i].mapped = (uint8_t *)gpu_buffer_mapped(g_gpu, g_rings[i].buffer);
    }
}

void make_targets()
{
    g_canvas.make(g_gpu);
    for (uint32_t i = 0; i < k_picture_targets; i++) {
        s_target_entry &target = g_target_entries[i];
        target.image = g_canvas.images[i];
        target.width = target.height = target.host_width = target.host_height = k_picture_size;
        target.host_format = k_picture_format;
        target.scale = 1;
        g_bound_color[i] = &target;
    }
}

void open_backend()
{
    s_gpu_backend_create_info info = {};
    info.device_index = -1;
    info.log = keep_log;
    info.shader_abi = SHADER_PACK_VERSION;
    if (!g_checks.expect(metal_gpu_backend_create(&info, &g_gpu) == k_gpu_ok, "the backend is made"))
        exit(g_checks.exit_code());
}

void start_frontend()
{
    open_backend();
    g_started = 1;
    watch_draws();
    make_rings();
    make_targets();
    register_shaders();
}

struct WaterStreams {
    std::vector<float> mesh, corners, surface;
};

WaterStreams streams_of(const Water &water)
{
    WaterStreams streams;
    for (const Patch &patch : water)
        for (const Corner &corner : patch.corner) {
            const float index = (float)(streams.corners.size() / 2);
            streams.corners.insert(streams.corners.end(), {index, index});
            streams.mesh.insert(streams.mesh.end(), corner.value, corner.value + k_mesh_floats);
            streams.surface.insert(streams.surface.end(), corner.value + k_mesh_floats,
                                   corner.value + k_corner_floats);
        }
    return streams;
}

s_port_gpu_stream stream_of(const std::vector<float> &data, uint32_t floats)
{
    s_port_gpu_stream stream = {};
    stream.data = data.data();
    stream.size = (uint32_t)(data.size() * sizeof(float));
    stream.stride = floats * (uint32_t)sizeof(float);
    return stream;
}

s_port_gpu_draw draw_of(const WaterStreams &streams, const Look &look)
{
    const ShaderObjects &objects = g_shader_objects[look.shader];
    s_port_gpu_draw draw = {};
    draw.vertex_shader = &objects.vertex;
    draw.pixel_shader = look.shows_weights ? &objects.weights_pixel : &objects.attributes_pixel;
    draw.declaration = k_water_elements;
    draw.stream_mask = 7;
    draw.streams[0] = stream_of(streams.mesh, k_mesh_floats);
    draw.streams[1] = stream_of(streams.corners, 6);
    draw.streams[2] = stream_of(streams.surface, k_surface_floats);
    draw.state.cull_mode = look.cull_mode;
    for (uint32_t i = 0; i < k_picture_targets; i++) {
        draw.state.blend_control[i] = 0x00010001u;
        draw.state.color_write_enable[i] = 0xf;
    }
    return draw;
}

void submit_water(const Water &water, const Look &look, Tessellator tessellator)
{
    static std::vector<uint32_t> s_factor_memory(3u << 12);
    const uint32_t patches = (uint32_t)water.size();
    const uint32_t bytes = patches * 3u * (uint32_t)sizeof(float);
    float *levels = water_factor_buffer(s_factor_memory.data(), bytes)->factors;
    for (uint32_t p = 0; p < patches; p++)
        memcpy(levels + 3u * p, water[p].level, sizeof(water[p].level));
    const WaterStreams streams = streams_of(water);
    s_port_gpu_draw draw = draw_of(streams, look);
    draw.indices.data = s_factor_memory.data();
    draw.indices.size = bytes;
    draw.indices.index_size = 4;
    const uint32_t tessellation = g_gpu->caps.tessellation;
    g_gpu->caps.tessellation = tessellator == Tessellator::gpu ? tessellation : 0;
    port_gpu_draw_tessellated(&draw, ~0ull, 17, 0, 0, patches, 2, k_minimum_level, k_maximum_level);
    g_gpu->caps.tessellation = tessellation;
}

void begin_picture()
{
    g_patches_drawn = 0;
    begin_frame();
    for (s_target_entry &target : g_target_entries) {
        target.pending_clear_flags = k_gpu_clear_color;
        for (float &component : target.pending_clear_color)
            component = k_no_color;
    }
    ensure_pass(false, 0xf);
}

Picture end_picture()
{
    end_pass();
    g_canvas.copy_out(g_gpu);
    gpu_frame_end(g_gpu, 1);
    g_frame_open = 0;
    gpu_wait_idle(g_gpu);
    return g_canvas.read(g_gpu);
}

Picture picture_of(const Water &water, const Look &look, Tessellator tessellator)
{
    begin_picture();
    submit_water(water, look, tessellator);
    return end_picture();
}

Picture gpu_picture_of(const Water &water, const Look &look, const std::string &what)
{
    const Picture picture = picture_of(water, look, Tessellator::gpu);
    g_checks.expect(g_patches_drawn == water.size(), what + ": the GPU tessellates " + std::to_string(g_patches_drawn) +
                                                         " of " + std::to_string(water.size()) + " patches");
    return picture;
}

float random_between(float low, float high) { return std::uniform_real_distribution<float>(low, high)(g_random); }

Corner corner_at(float x, float y, float height_scale)
{
    Corner corner;
    for (float &value : corner.value)
        value = random_between(-1.0f, 1.0f);
    corner.value[0] = x;
    corner.value[1] = y;
    corner.value[k_height_scale] = height_scale;
    return corner;
}

Patch patch_of(const Corner &a, const Corner &b, const Corner &c, float level_ab, float level_bc, float level_ca)
{
    return {{a, b, c}, {level_ab, level_bc, level_ca}};
}

Patch large_patch(float level_ab, float level_bc, float level_ca, float height_scale = 0.0f)
{
    return patch_of(corner_at(-0.9f, -0.8f, height_scale), corner_at(0.1f, 0.85f, height_scale),
                    corner_at(0.9f, -0.7f, height_scale), level_ab, level_bc, level_ca);
}

Patch reversed(const Patch &patch)
{
    return patch_of(patch.corner[0], patch.corner[2], patch.corner[1], patch.level[2], patch.level[1], patch.level[0]);
}

void expect_same_picture(const Picture &gpu, const Picture &cpu, float tolerance, uint32_t border_pixels,
                         const std::string &what)
{
    const Difference difference = difference_of(gpu, cpu, tolerance);
    char text[200];
    snprintf(text, sizeof(text), "%s: %u pixels compared, %u uncovered in one, %u differ by over %g, largest %g",
             what.c_str(), difference.compared, difference.coverage, difference.values, tolerance, difference.largest);
    g_checks.expect(difference.compared > 0 && difference.coverage <= border_pixels &&
                        difference.values <= border_pixels, text);
}

void test_patches_look_like_the_grid()
{
    for (const auto &levels : std::vector<std::array<float, 3>>{{1, 1, 1}, {15, 15, 15}, {2.5f, 7.3f, 11.9f}}) {
        const Water water = {large_patch(levels[0], levels[1], levels[2])};
        const Picture cpu = picture_of(water, {}, Tessellator::cpu);
        const Picture gpu = gpu_picture_of(water, {}, "one patch");
        expect_same_picture(gpu, cpu, k_affine_tolerance, 4, "one patch, position and interpolants");
    }
}

Water mosaic(uint32_t cells)
{
    Water water;
    const float size = 1.8f / (float)cells;
    const auto level = [] { return random_between(0.0f, 15.0f); };
    for (uint32_t i = 0; i < cells * cells; i++) {
        const float x = -0.9f + size * (float)(i % cells), y = -0.9f + size * (float)(i / cells);
        water.push_back(patch_of(corner_at(x, y, 0), corner_at(x, y + size, 0), corner_at(x + size, y, 0), level(),
                                 level(), level()));
        water.push_back(patch_of(corner_at(x + size, y + size, 0), corner_at(x + size, y, 0),
                                 corner_at(x, y + size, 0), level(), level(), level()));
    }
    return water;
}

void test_every_patch_gets_its_own_data()
{
    const Water water = mosaic(6);
    const Picture cpu = picture_of(water, {}, Tessellator::cpu);
    const Picture gpu = gpu_picture_of(water, {}, "a mosaic");
    expect_same_picture(gpu, cpu, k_affine_tolerance, k_picture_size, "a mosaic of patches");
}

void expect_same_coverage(const Water &water, uint32_t cull_mode, bool is_visible, const std::string &what)
{
    Look look;
    look.cull_mode = cull_mode;
    const uint32_t cpu = picture_of(water, look, Tessellator::cpu).covered();
    const uint32_t gpu = gpu_picture_of(water, look, what).covered();
    const uint32_t apart = cpu > gpu ? cpu - gpu : gpu - cpu;
    g_checks.expect((cpu != 0) == is_visible && (gpu != 0) == is_visible && apart <= 4,
                    what + ": " + std::to_string(cpu) + " pixels from the CPU, " + std::to_string(gpu) +
                        " from the GPU");
}

void test_winding()
{
    const Patch front = large_patch(3, 5, 7);
    expect_same_coverage({front}, k_cull_back, true, "a front face with back faces culled");
    expect_same_coverage({front}, k_cull_front, false, "a front face with front faces culled");
    expect_same_coverage({reversed(front)}, k_cull_back, false, "a back face with back faces culled");
    expect_same_coverage({reversed(front)}, k_cull_front, true, "a back face with front faces culled");
}

Patch patch_along_edge(uint32_t edge, const std::array<float, 3> &levels)
{
    constexpr float k_far_away = 40.0f;
    const float left = -0.9f + 0.6f * (float)edge, right = left + 0.55f;
    Patch patch;
    patch.corner[edge] = corner_at(right, -0.9f, 0);
    patch.corner[(edge + 1) % 3] = corner_at(left, -0.9f, 0);
    patch.corner[(edge + 2) % 3] = corner_at(left, k_far_away, 0);
    std::copy(levels.begin(), levels.end(), patch.level);
    return patch;
}

void test_edge_factors()
{
    Look look;
    look.shows_weights = true;
    const std::array<float, 3> orders[] = {{1, 3, 7}, {3, 7, 1}, {7, 1, 3}, {7, 3, 1}, {1, 7, 3}, {3, 1, 7}};
    for (const auto &levels : orders) {
        const Water water = {patch_along_edge(0, levels), patch_along_edge(1, levels), patch_along_edge(2, levels)};
        const Picture cpu = picture_of(water, look, Tessellator::cpu);
        const Picture gpu = gpu_picture_of(water, look, "uneven edges");
        for (uint32_t edge = 0; edge < 3; edge++) {
            const uint32_t wanted = (uint32_t)levels[edge] + 1u;
            const uint32_t from_cpu = segments_along(cpu, edge), from_gpu = segments_along(gpu, edge);
            g_checks.expect(from_cpu == wanted && from_gpu == wanted,
                            "edge " + std::to_string(edge) + " of factor " + std::to_string(wanted) + ": " +
                                std::to_string(from_cpu) + " segments from the CPU, " + std::to_string(from_gpu) +
                                " from the GPU");
        }
    }
}

void test_displaced_surface()
{
    constexpr float k_wave = 0.04f, k_wave_tolerance = 0.2f * k_wave;
    Look look;
    look.shows_weights = true;
    const Water water = {large_patch(15, 15, 15, k_wave)};
    const Picture cpu = picture_of(water, look, Tessellator::cpu);
    const Picture gpu = gpu_picture_of(water, look, "a wave");
    expect_same_picture(gpu, cpu, k_wave_tolerance, 40, "a wave at the largest factor");
}

uint32_t holes_between(const Picture &picture, float low, float high)
{
    uint32_t holes = 0;
    const auto pixel = [](float clip) { return (uint32_t)((clip * 0.5f + 0.5f) * (float)k_picture_size); };
    for (uint32_t y = pixel(low); y < pixel(high); y++)
        for (uint32_t x = pixel(low); x < pixel(high); x++)
            holes += picture.is_covered(y * k_picture_size + x) ? 0u : 1u;
    return holes;
}

void test_shared_edges()
{
    constexpr float k_wave = 0.05f;
    const Corner a = corner_at(-0.9f, -0.9f, k_wave), b = corner_at(-0.9f, 0.9f, k_wave);
    const Corner c = corner_at(0.9f, 0.9f, k_wave), d = corner_at(0.9f, -0.9f, k_wave);
    for (const float shared : {1.0f, 4.6f, 9.0f, 14.2f}) {
        const Water water = {patch_of(a, b, d, 2.0f, shared, 13.0f), patch_of(c, d, b, 6.0f, shared, 1.0f)};
        const uint32_t cpu = holes_between(picture_of(water, {}, Tessellator::cpu), -0.8f, 0.8f);
        const uint32_t gpu = holes_between(gpu_picture_of(water, {}, "a shared edge"), -0.8f, 0.8f);
        g_checks.expect(cpu == 0 && gpu == 0, "a shared edge of level " + std::to_string(shared) + " has no cracks: " +
                                                  std::to_string(cpu) + " holes from the CPU, " +
                                                  std::to_string(gpu) + " from the GPU");
    }
}

void test_draws_share_a_pass()
{
    const Water water = mosaic(4);
    const Water first(water.begin(), water.begin() + 11), second(water.begin() + 11, water.end());
    const Picture cpu = picture_of(water, {}, Tessellator::cpu);
    begin_picture();
    submit_water(first, {}, Tessellator::gpu);
    submit_water(second, {}, Tessellator::gpu);
    const Picture gpu = end_picture();
    g_checks.expect(g_patches_drawn == water.size(), "two draws in a pass: the GPU tessellates both");
    expect_same_picture(gpu, cpu, k_affine_tolerance, k_picture_size, "two draws in a pass");
}

uint32_t logged(const std::string &text)
{
    uint32_t lines = 0;
    for (const std::string &line : g_log)
        lines += line.find(text) != std::string::npos ? 1u : 0u;
    return lines;
}

Picture picture_with_patches_at_the_end(const Water &water, uint32_t bytes_past_the_end)
{
    g_moves_patches = true;
    g_bytes_past_the_end = bytes_past_the_end;
    const Picture picture = gpu_picture_of(water, {}, "patches moved to the end of their stream");
    g_moves_patches = false;
    return picture;
}

void test_factors_outside_their_stream_are_not_drawn()
{
    const std::string skipped = "a tessellated draw without its pipeline, factors or rendering (skipped)";
    const Water water = {large_patch(3, 5, 7), large_patch(7, 3, 5)};
    const Picture cpu = picture_of(water, {}, Tessellator::cpu);
    expect_same_picture(picture_with_patches_at_the_end(water, 0), cpu, k_affine_tolerance, 8,
                        "factors that end with their stream");
    g_checks.expect(logged(skipped) == 0, "factors that end with their stream are not refused");
    const uint32_t covered = picture_with_patches_at_the_end(water, (uint32_t)sizeof(float)).covered();
    g_checks.expect(covered == 0, "factors that end a word past their stream: nothing is drawn, " +
                                      std::to_string(covered) + " pixels are");
    g_checks.expect(logged(skipped) == 1, "and the log says the draw is skipped");
    expect_same_picture(gpu_picture_of(water, {}, "the next draw"), cpu, k_affine_tolerance, 8, "the next draw");
}

void test_refused_patches_are_drawn_by_the_cpu()
{
    for (const Template &refused : water_templates()) {
        if (refused.refusal == nullptr)
            continue;
        Look look;
        look.shader = refused.name;
        const Water water = {large_patch(3, 5, 7)};
        const Picture cpu = picture_of(water, look, Tessellator::cpu);
        for (const char *frame : {" first", " later"}) {
            const Picture asked = picture_of(water, look, Tessellator::gpu);
            g_checks.expect(g_patches_drawn == 0, std::string(refused.name) + frame + " frame: no patch is drawn");
            expect_same_picture(asked, cpu, 0.0f, 0, std::string(refused.name) + frame + " frame");
        }
        const std::string line = std::string(refused.name) + " entry 3 type 18";
        g_checks.expect(logged(line) == 1 && logged("(the CPU tessellates it): ") != 0,
                        std::string(refused.name) + " is reported once");
        g_checks.expect(logged(refused.refusal) != 0, std::string("a refusal says ") + refused.refusal);
    }
}

void test_pending_patches_are_drawn_by_the_cpu()
{
    constexpr uint32_t k_frame_limit = 2000, k_frame_us = 5000;
    const Water water = {large_patch(3, 5, 7)};
    uint32_t frame = 0;
    for (; frame < k_frame_limit && picture_of(water, {}, Tessellator::cpu).covered() == 0; frame++)
        usleep(k_frame_us);
    const Picture cpu = picture_of(water, {}, Tessellator::cpu);
    g_checks.expect(cpu.covered() != 0, "the CPU path's pipeline is ready");
    uint32_t cpu_frames = 0, empty_frames = 0;
    for (frame = 0; frame < k_frame_limit; frame++) {
        const Picture picture = picture_of(water, {}, Tessellator::gpu);
        empty_frames += picture.covered() == 0 ? 1u : 0u;
        if (g_patches_drawn != 0)
            break;
        cpu_frames++;
        usleep(k_frame_us);
    }
    g_checks.expect(cpu_frames != 0, "the CPU draws while the patch pipeline is pending");
    g_checks.expect(empty_frames == 0, "no frame lacks its water, " + std::to_string(empty_frames) + " do");
    g_checks.expect(frame < k_frame_limit, "the GPU takes over after " + std::to_string(cpu_frames) + " frames");
}

void test_tessellation_can_be_turned_off()
{
    const Water water = {large_patch(3, 5, 7)};
    const Picture picture = picture_of(water, {}, Tessellator::gpu);
    g_checks.expect(gpu_caps(g_gpu)->tessellation == 0, "HALO3_METAL_TESSELLATION=0 turns the tessellator off");
    g_checks.expect(g_patches_drawn == 0 && picture.covered() != 0, "the CPU draws the water");
}

uint32_t tessellation_of_another_backend()
{
    s_gpu_backend_create_info info = {};
    info.device_index = -1;
    info.log = keep_log;
    info.shader_abi = SHADER_PACK_VERSION;
    s_gpu_backend *another = nullptr;
    if (!g_checks.expect(metal_gpu_backend_create(&info, &another) == k_gpu_ok, "another backend is made"))
        return 0;
    const uint32_t tessellation = gpu_caps(another)->tessellation;
    gpu_backend_destroy(another);
    return tessellation;
}

void test_the_switch_is_read_once()
{
    const Water water = {large_patch(3, 5, 7)};
    gpu_picture_of(water, {}, "asked for at the start");
    setenv("HALO3_METAL_TESSELLATION", "0", 1);
    gpu_picture_of(water, {}, "switched off later in the process");
    g_checks.expect(tessellation_of_another_backend() != 0, "a backend made after the change keeps the first reading");
}

void test_the_cpu_tessellates_unless_asked()
{
    const Water water = {large_patch(3, 5, 7)};
    const Picture picture = picture_of(water, {}, Tessellator::gpu);
    g_checks.expect(gpu_caps(g_gpu)->tessellation != 0, "the backend keeps its tessellator");
    g_checks.expect(g_patches_drawn == 0 && picture.covered() != 0,
                    "without HALO3_METAL_TESSELLATION=1 the CPU draws a version 2 pack's water");
}

s_gpu_graphics_state patch_state()
{
    s_gpu_graphics_state state;
    gpu_graphics_state_default(&state, k_gpu_format_r16g16b16a16_sfloat, k_gpu_format_undefined);
    state.topology = k_gpu_topology_patch_list;
    return state;
}

void expect_patch_pipeline(uint32_t vertex_shader, const s_shader_pack_shader_info &surface)
{
    uint32_t declaration_hash = 0;
    const s_xenos_vertex_declaration *declaration = declaration_for(k_water_patch_elements, &declaration_hash);
    const uint32_t pixel_shader = shader_pack_find(g_pack, k_shader_pack_kind_template, surface.name,
                                                   surface.entry_point, k_shader_pack_stage_pixel, surface.vertex_type);
    const s_gpu_graphics_state state = patch_state();
    const s_gpu_pipeline *pipeline =
        gpu_pack_graphics_pipeline(g_gpu, g_pack, vertex_shader, pixel_shader, declaration, &state);
    g_checks.expect(pixel_shader != SHADER_PACK_NOT_FOUND && pipeline != nullptr &&
                        gpu_pipeline_draws_patches(g_gpu, pipeline),
                    std::string("a patch pipeline of ") + surface.name + " entry " +
                        std::to_string(surface.entry_point));
}

int run_with_pack(const std::string &path)
{
    g_pack = shader_pack_open(path.c_str());
    if (!g_checks.expect(g_pack != nullptr, std::string("the pack opens ") + shader_pack_last_error()))
        return g_checks.exit_code();
    open_backend();
    uint32_t surfaces = 0;
    for (uint32_t i = 0; i < shader_pack_shader_count(g_pack); i++) {
        s_shader_pack_shader_info info;
        uint32_t patch_shaders[3];
        if (!shader_pack_get_shader(g_pack, i, &info) || !shader_pack_find_water_patch(g_pack, &info, patch_shaders))
            continue;
        surfaces++;
        expect_patch_pipeline(i, info);
    }
    g_checks.expect(surfaces != 0, "the pack has " + std::to_string(surfaces) + " water surfaces");
    gpu_backend_destroy(g_gpu);
    return g_checks.exit_code();
}

}

int main(int, char **argv)
{
    setvbuf(stdout, nullptr, _IOLBF, 0);
    return strcmp(argv[1], "pack") == 0 ? run_with_pack(argv[2]) : run(argv[1], argv[2]);
}
