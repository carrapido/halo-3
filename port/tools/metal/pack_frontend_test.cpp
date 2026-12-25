#include "../../sdk/d3d/gpu_device.cpp"

#include <stdio.h>
#include <vector>

static int g_failures;

static void check(bool ok, const char *what)
{
    printf("%s %s\n", ok ? "ok  " : "FAIL", what);
    g_failures += ok ? 0 : 1;
}

struct FakeModule {
    std::vector<uint32_t> code;
    bool refused;
};

static std::vector<FakeModule> g_modules;
static std::vector<uint32_t> g_modules_asked;
static uint32_t g_vertex_type;

extern "C" {
void port_write_error(const char *text) { fputs(text, stdout); }
unsigned long port_config_revision(void) { return 0; }
unsigned int PORT_MS_ABI port_config_anisotropy(void) { return 0; }
uint32_t PORT_MS_ABI GetCurrentThreadId(void) { return 1; }
unsigned int shader_pack_module_count(const s_shader_pack *) { return (unsigned int)g_modules.size(); }
uint64_t shader_pack_module_hash(const s_shader_pack *, uint32_t module) { return 0xabc0u + module; }
const uint32_t *shader_pack_module_code(s_shader_pack *, uint32_t module, size_t *size)
{
    *size = g_modules[module].code.size() * sizeof(uint32_t);
    return g_modules[module].code.data();
}
int shader_pack_get_shader(const s_shader_pack *, uint32_t, s_shader_pack_shader_info *out)
{
    *out = {};
    out->name = "fake";
    out->vertex_type = g_vertex_type;
    return 1;
}
int shader_pack_find_water_patch(const s_shader_pack *, const s_shader_pack_shader_info *, uint32_t shaders[3])
{
    shaders[0] = shaders[1] = shaders[2] = 0;
    return 1;
}
}

struct Recorded {
    s_gpu_graphics_state state;
    uint32_t stride;
    uint32_t draws, vertex_count, indexed_draws, index_count, first_index, index_offset;
    int32_t vertex_offset;
};
static Recorded g_recorded;

static uint64_t fake_nothing() { return 0; }
static gpu_shader fake_module(s_gpu_backend *, s_shader_pack *, uint32_t module, const char **)
{
    g_modules_asked.push_back(module);
    return g_modules[module].refused ? GPU_NULL_HANDLE : (gpu_shader)(uintptr_t)(module + 1u);
}
static s_gpu_pipeline *fake_pipeline(s_gpu_backend *, s_shader_pack *, uint32_t, uint32_t,
                                     const s_xenos_vertex_declaration *declaration, const s_gpu_graphics_state *state)
{
    g_recorded.state = *state;
    g_recorded.stride = declaration->stream_size[0];
    return (s_gpu_pipeline *)(uintptr_t)16;
}
static uint32_t fake_streams(const s_gpu_backend *, const s_gpu_pipeline *) { return 1; }
static void fake_draw(s_gpu_backend *, uint32_t vertices, uint32_t, uint32_t, uint32_t)
{
    g_recorded.draws++;
    g_recorded.vertex_count = vertices;
}
static void fake_index_buffer(s_gpu_backend *, const s_gpu_buffer *, uint32_t offset, uint32_t)
{
    g_recorded.index_offset = offset;
}
static void fake_draw_indexed(s_gpu_backend *, uint32_t indices, uint32_t, uint32_t first, int32_t vertex_offset, uint32_t)
{
    g_recorded.indexed_draws++;
    g_recorded.index_count = indices;
    g_recorded.first_index = first;
    g_recorded.vertex_offset = vertex_offset;
}

static s_gpu_backend g_fake_gpu;
static std::vector<uint8_t> g_ring_memory(4u << 20);
static int g_vertex_shader;
static s_target_entry g_depth_target;

static void start_device(uint32_t kind)
{
    static s_gpu_backend_ops ops;
    static const uint32_t rendering = 1, extent = 64;
    void *nothing = (void *)fake_nothing;
    for (size_t i = 0; i < sizeof(ops) / sizeof(void *); i++)
        memcpy((uint8_t *)&ops + i * sizeof(void *), &nothing, sizeof(nothing));
    ops.pack_shader_module = fake_module;
    ops.pack_graphics_pipeline = fake_pipeline;
    ops.pipeline_vertex_streams = fake_streams;
    ops.cmd_draw = fake_draw;
    ops.cmd_draw_indexed = fake_draw_indexed;
    ops.cmd_bind_index_buffer = fake_index_buffer;
    g_fake_gpu = {};
    g_fake_gpu.ops = &ops;
    g_fake_gpu.rendering_ptr = &rendering;
    g_fake_gpu.rendering_width_ptr = g_fake_gpu.rendering_height_ptr = &extent;
    g_fake_gpu.caps.kind = kind;
    g_fake_gpu.caps.frames_in_flight = 1;
    g_gpu = &g_fake_gpu;
    g_started = 1;
    g_ring_size = (uint32_t)g_ring_memory.size();
    g_ring_headroom = 0;
    g_rings[0].buffer = (s_gpu_buffer *)(uintptr_t)16;
    g_rings[0].mapped = g_ring_memory.data();
    g_depth_target.image = (s_gpu_image *)(uintptr_t)16;
    g_depth_target.width = g_depth_target.host_width = 64;
    g_depth_target.height = g_depth_target.host_height = 64;
    g_depth_target.depth = 1;
    g_depth_target.host_format = k_gpu_format_d32_sfloat_s8_uint;
    g_bound_depth = &g_depth_target;
    if (g_shaders.count == 0) {
        s_shader_entry &entry = g_shaders.push()->slots[0];
        entry.pack_info_cached = 1;
        entry.bindings_prepared = true;
        entry.reads_instance = 2;
        map_set(&g_shader_index, key_of(&g_vertex_shader), 0);
    }
    g_pipelines.count = 0;
    g_pipeline_index.count = 0;
    if (g_pipeline_index.keys)
        memset(g_pipeline_index.keys, 0, g_pipeline_index.capacity * sizeof(uint64_t));
    g_recorded = {};
}

static const s_xenos_d3d_vertex_element k_position_only[] = {
    { 0, 0, (uint32_t)k_xenos_decltype_float3, 0, k_xenos_declusage_position, 0 },
    { 0xff, 0, (uint32_t)k_xenos_decltype_unused, 0, 0, 0 },
};

static s_port_gpu_draw depth_draw(const std::vector<float> &vertices, uint32_t stride)
{
    s_port_gpu_draw draw = {};
    draw.vertex_shader = &g_vertex_shader;
    draw.declaration = k_position_only;
    draw.state.z_enable = 1;
    draw.state.z_write_enable = 1;
    draw.state.z_func = 3;
    draw.stream_mask = 1;
    draw.streams[0].data = vertices.data();
    draw.streams[0].size = (uint32_t)(vertices.size() * sizeof(float));
    draw.streams[0].stride = stride;
    return draw;
}

static std::vector<uint32_t> drawn_indices()
{
    std::vector<uint32_t> indices(g_recorded.index_count);
    memcpy(indices.data(), g_ring_memory.data() + g_recorded.index_offset + g_recorded.first_index * 4u,
           indices.size() * 4u);
    return indices;
}

static void test_fans()
{
    const std::vector<float> vertices(8 * 3);
    const uint16_t indices[] = { 0, 1, 2, 3, 0xffff, 4, 5, 6 };
    s_port_gpu_draw draw = depth_draw(vertices, 12);

    start_device(k_gpu_backend_metal);
    port_gpu_draw(&draw, ~0ull, PORT_GPU_PT_TRIANGLEFAN, 2, 5, 0, 0, nullptr);
    check(g_recorded.state.topology == k_gpu_topology_triangle_list, "no fans: the pipeline takes a triangle list");
    check(g_recorded.draws == 0 && drawn_indices() == std::vector<uint32_t>({ 3, 4, 2, 4, 5, 2, 5, 6, 2 }),
          "no fans: an auto-indexed fan is drawn as its triangles");

    draw.indices.data = indices;
    draw.indices.size = sizeof(indices);
    draw.indices.index_size = 2;
    draw.state.primitive_reset_enable = 1;
    start_device(k_gpu_backend_metal);
    port_gpu_draw(&draw, ~0ull, PORT_GPU_PT_TRIANGLEFAN, 0, 8, 1, 1, nullptr);
    check(g_recorded.state.primitive_restart == 0 && g_recorded.vertex_offset == 1 &&
              drawn_indices() == std::vector<uint32_t>({ 1, 2, 0, 2, 3, 0, 5, 6, 4 }),
          "no fans: an indexed fan keeps its restarts and base vertex");

    start_device(k_gpu_backend_none);
    g_fake_gpu.caps.triangle_fans = 1;
    port_gpu_draw(&draw, ~0ull, PORT_GPU_PT_TRIANGLEFAN, 2, 5, 0, 0, nullptr);
    check(g_recorded.state.topology == k_gpu_topology_triangle_fan && g_recorded.draws == 1 &&
              g_recorded.vertex_count == 5 && g_recorded.indexed_draws == 0,
          "native fans: a fan stays a fan");
}

static void test_strides()
{
    const std::vector<float> vertices(8 * 8);
    s_port_gpu_draw draw = depth_draw(vertices, 32);
    start_device(k_gpu_backend_metal);
    port_gpu_draw(&draw, ~0ull, PORT_GPU_PT_TRIANGLELIST, 0, 3, 0, 0, nullptr);
    check(g_recorded.stride == 32, "static stride: the pipeline gets the bound stream's stride");
    draw.streams[0].stride = 16;
    port_gpu_draw(&draw, ~0ull, PORT_GPU_PT_TRIANGLELIST, 0, 3, 0, 0, nullptr);
    check(g_recorded.stride == 16, "static stride: another stride makes another pipeline");
    start_device(k_gpu_backend_none);
    g_fake_gpu.caps.extended_dynamic_state = 1;
    port_gpu_draw(&draw, ~0ull, PORT_GPU_PT_TRIANGLELIST, 0, 3, 0, 0, nullptr);
    check(g_recorded.stride == 12, "dynamic stride: the pipeline keeps the declaration's");
}

static void draw_water_patch(uint32_t kind, uint32_t tessellation)
{
    static const s_xenos_d3d_vertex_element elements[] = {
        { 0, 0, (uint32_t)k_xenos_decltype_float3, 0, k_xenos_declusage_position, 0 },
        { 1, 0, (uint32_t)k_xenos_decltype_float2, 0, k_xenos_declusage_color, 0 },
        { 1, 8, (uint32_t)k_xenos_decltype_float2, 0, k_xenos_declusage_color, 1 },
        { 1, 16, (uint32_t)k_xenos_decltype_float2, 0, k_xenos_declusage_color, 2 },
        { 0xff, 0, (uint32_t)k_xenos_decltype_unused, 0, 0, 0 },
    };
    static const std::vector<float> mesh = { 0, 0, 0, 1, 0, 0, 0, 1, 0 }, corners = { 0, 0, 1, 1, 2, 2 };
    static const uint32_t factor_memory[3] = {};
    start_device(kind);
    g_fake_gpu.caps.tessellation = tessellation;
    s_port_gpu_draw draw = depth_draw(mesh, 12);
    draw.declaration = elements;
    draw.stream_mask = 3;
    draw.streams[1].data = corners.data();
    draw.streams[1].size = (uint32_t)(corners.size() * sizeof(float));
    draw.streams[1].stride = 24;
    draw.indices.data = factor_memory;
    draw.indices.size = sizeof(factor_memory);
    draw.indices.index_size = 4;
    float *factors = water_factor_buffer(factor_memory, sizeof(factor_memory))->factors;
    factors[0] = factors[1] = factors[2] = 1.0f;
    g_vertex_type = k_shader_pack_vertex_water;
    g_shaders.items[0].slots[0].pack_vertex_type = k_shader_pack_vertex_water;
    port_gpu_draw_tessellated(&draw, ~0ull, 17, 0, 0, 1, 2, 1.0f, 15.0f);
    g_shaders.items[0].slots[0].pack_vertex_type = 0;
    g_vertex_type = 0;
}

static void test_water()
{
    draw_water_patch(k_gpu_backend_metal, 1);
    check(g_recorded.state.topology == k_gpu_topology_triangle_list && g_recorded.index_count == 12,
          "Metal with tessellation: the water patch is expanded on the CPU");
    draw_water_patch(k_gpu_backend_metal, 0);
    check(g_recorded.state.topology == k_gpu_topology_triangle_list && g_recorded.index_count == 12,
          "Metal without tessellation: the water patch is expanded on the CPU");
    draw_water_patch(k_gpu_backend_none, 1);
    check(g_recorded.state.topology == k_gpu_topology_patch_list && g_recorded.vertex_count == 1,
          "another backend with tessellation: the water patch goes to the tessellator");
}

static FakeModule module_with(uint32_t capability, bool refused = false)
{
    return { { 0x07230203u, 0x10000u, 0, 1, 0, 2u << 16 | 17u, 1u, 2u << 16 | 17u, capability, 0 }, refused };
}

static bool preload(uint32_t kind, uint32_t tessellation, std::vector<FakeModule> modules)
{
    start_device(kind);
    g_fake_gpu.caps.tessellation = tessellation;
    g_modules = std::move(modules);
    g_modules_asked.clear();
    return preload_source_pack(nullptr);
}

static void test_preload()
{
    const FakeModule shader = module_with(1), tessellation = module_with(3), refused = module_with(1, true);
    const std::vector<uint32_t> outer = { 0, 2 }, all = { 0, 1, 2 };
    check(preload(k_gpu_backend_metal, 1, { shader, tessellation, shader }) && g_modules_asked == outer,
          "Metal: tessellation modules are never asked for");
    check(preload(k_gpu_backend_metal, 1, { shader, refused, shader }) && g_modules_asked == all,
          "Metal: a refused module does not refuse the pack");
    check(!preload(k_gpu_backend_metal, 1, { refused, tessellation, refused }),
          "Metal: a pack without one usable module is refused");
    check(!preload(k_gpu_backend_none, 1, { shader, refused, shader }), "another backend: a refused module refuses the pack");
    check(preload(k_gpu_backend_none, 1, { shader, tessellation, shader }) && g_modules_asked == all,
          "another backend with tessellation: tessellation modules are loaded");
}

int main()
{
    test_fans();
    test_strides();
    test_water();
#ifndef PACK_FRONTEND_TEST_BASE
    test_preload();
#endif
    printf("%d failures\n", g_failures);
    return g_failures != 0;
}
