#import <Foundation/Foundation.h>

#include <map>
#include <mutex>
#include <set>
#include <stdio.h>
#include <string.h>
#include <string>
#include <tuple>
#include <vector>
#include <zlib.h>

#include "../../sdk/d3d/gpu_backend.h"
#include "../../sdk/d3d/metal_pack_vertex.h"
#include "../../sdk/d3d/xenos_vertex.h"
#include "../../shaders/shader_pack.h"
#include "pack_test_support.h"

struct PackStream {
    const uint8_t *next_in;
    uint32_t avail_in, total_in;
    uint8_t *next_out;
    uint32_t avail_out, total_out;
};

extern "C" int PORT_MS_ABI z_inflateInit2_(PackStream *stream, int, const char *, int)
{
    stream->total_out = 0;
    return Z_OK;
}

extern "C" int PORT_MS_ABI z_inflate(PackStream *stream, int)
{
    uLongf bytes = stream->avail_out;
    const int result = uncompress(stream->next_out, &bytes, stream->next_in, stream->avail_in);
    stream->total_out = (uint32_t)bytes;
    stream->avail_out -= (uint32_t)bytes;
    stream->avail_in = 0;
    return result == Z_OK ? Z_STREAM_END : result;
}

extern "C" int PORT_MS_ABI z_inflateEnd(PackStream *) { return Z_OK; }

extern "C" int port_window_is_focused(void) { return 1; }

namespace {

constexpr uint32_t k_target_size = 16, k_buffer_bytes = 1u << 20, k_frames_of_stats = 120;
constexpr uint32_t k_image_dims = k_shader_pack_image_buffer + 1;
constexpr uint32_t k_spirv_header_words = 5, k_spirv_op_array_length = 68;

struct Shader {
    uint32_t index;
    s_shader_pack_shader_info info;
};

struct Pair {
    Shader vertex, pixel;
};

struct Fixtures {
    s_gpu_image *colors[2], *depth;
    s_gpu_image *textures[k_image_dims];
    s_gpu_buffer *buffer;
    gpu_sampler sampler;
};

s_shader_pack *g_pack;
s_gpu_backend *g_gpu;
Fixtures g_fixtures;
std::vector<std::string> g_log;

uint32_t logged(const char *text)
{
    uint32_t lines = 0;
    for (const std::string &line : g_log)
        lines += line.find(text) != std::string::npos ? 1u : 0u;
    return lines;
}

std::vector<Shader> shaders_of(uint32_t stage)
{
    std::vector<Shader> shaders;
    for (uint32_t i = 0; i < shader_pack_shader_count(g_pack); i++) {
        Shader shader = {i, {}};
        if (shader_pack_get_shader(g_pack, i, &shader.info) && shader.info.stage == stage)
            shaders.push_back(shader);
    }
    return shaders;
}

std::vector<Pair> same_name_pairs()
{
    std::multimap<std::tuple<uint32_t, std::string, uint32_t>, Shader> pixels;
    const auto key_of = [](const Shader &s) {
        return std::make_tuple(s.info.kind, std::string(s.info.name), s.info.entry_point);
    };
    for (const Shader &pixel : shaders_of(k_shader_pack_stage_pixel))
        pixels.emplace(key_of(pixel), pixel);
    std::set<std::pair<uint32_t, uint32_t>> seen;
    std::vector<Pair> pairs;
    for (const Shader &vertex : shaders_of(k_shader_pack_stage_vertex)) {
        const auto range = pixels.equal_range(key_of(vertex));
        for (auto i = range.first; i != range.second; ++i)
            if (seen.insert({vertex.info.module_index, i->second.info.module_index}).second)
                pairs.push_back({vertex, i->second});
    }
    return pairs;
}

s_gpu_image *make_image(uint32_t view_type, uint32_t format, uint32_t usage, uint32_t size, uint32_t layers)
{
    s_gpu_image_desc desc = {};
    desc.view_type = view_type;
    desc.format = format;
    desc.width = desc.height = size;
    desc.depth = desc.mip_levels = 1;
    desc.array_layers = layers;
    desc.usage = usage;
    s_gpu_image *image = gpu_image_create(g_gpu, &desc);
    expect(image != nullptr, "an image");
    return image;
}

void make_fixtures()
{
    const uint32_t rgba8 = k_gpu_format_r8g8b8a8_unorm;
    Fixtures &f = g_fixtures;
    for (s_gpu_image *&color : f.colors)
        color = make_image(k_gpu_view_2d, rgba8, k_gpu_image_color_attachment, k_target_size, 1);
    f.depth = make_image(k_gpu_view_2d, gpu_caps(g_gpu)->depth_stencil_format, k_gpu_image_depth_stencil_attachment,
                         k_target_size, 1);
    for (s_gpu_image *&texture : f.textures)
        texture = make_image(k_gpu_view_2d, rgba8, 0, 1, 1);
    f.textures[k_shader_pack_image_3d] = make_image(k_gpu_view_3d, rgba8, 0, 1, 1);
    f.textures[k_shader_pack_image_cube] = make_image(k_gpu_view_cube, rgba8, 0, 1, 6);
    f.textures[k_shader_pack_image_2d_array] = make_image(k_gpu_view_2d_array, rgba8, 0, 1, 1);
    const uint32_t usage = k_gpu_buffer_uniform | k_gpu_buffer_storage | k_gpu_buffer_vertex;
    f.buffer = gpu_buffer_create(g_gpu, k_buffer_bytes, usage, k_gpu_memory_upload);
    memset(gpu_buffer_mapped(g_gpu, f.buffer), 0, k_buffer_bytes);
    s_gpu_sampler_desc sampler = {};
    sampler.max_lod = 1000.0f;
    f.sampler = gpu_sampler_create(g_gpu, &sampler);
}

void write_binding(gpu_bind_group group, const s_shader_pack_binding &binding, uint32_t element)
{
    const Fixtures &f = g_fixtures;
    const gpu_view view = gpu_image_view(g_gpu, f.textures[binding.image_dim]);
    switch (binding.descriptor_type) {
    case k_shader_pack_descriptor_sampler:
        return gpu_bind_write_sampler(g_gpu, group, binding.binding, element, f.sampler);
    case k_shader_pack_descriptor_sampled_image:
        return gpu_bind_write_image(g_gpu, group, binding.binding, element, k_gpu_binding_sampled_image, view);
    case k_shader_pack_descriptor_uniform_buffer:
        return gpu_bind_write_buffer(g_gpu, group, binding.binding, element, k_gpu_binding_uniform_buffer, f.buffer, 0,
                                     65536);
    case k_shader_pack_descriptor_storage_buffer:
        return gpu_bind_write_buffer(g_gpu, group, binding.binding, element, k_gpu_binding_storage_buffer, f.buffer, 0,
                                     k_buffer_bytes);
    default:
        expect(false, std::string("a known descriptor type for ") + binding.name);
    }
}

void bind_stage(s_gpu_pipeline *pipeline, uint32_t set, const Shader &shader)
{
    if (shader.info.binding_count == 0)
        return;
    const gpu_bind_layout layout = gpu_pipeline_bind_layout(g_gpu, pipeline, set);
    if (!expect(layout != GPU_NULL_HANDLE, std::string(shader.info.name) + " has a bind layout"))
        return;
    const gpu_bind_group group = gpu_bind_group_allocate(g_gpu, layout, k_gpu_bind_frame);
    for (uint32_t i = 0; i < shader.info.binding_count; i++) {
        s_shader_pack_binding binding;
        shader_pack_get_binding(g_pack, shader.index, i, &binding);
        for (uint32_t element = 0; element < binding.count; element++)
            write_binding(group, binding, element);
    }
    gpu_cmd_bind_group(g_gpu, pipeline, set, group);
}

s_xenos_vertex_declaration chosen_declaration(const Shader &shader)
{
    s_xenos_vertex_declaration declaration = {};
    metal_pack_vertex_declaration(shader.info.vertex_type, shader.info.entry_point, &declaration);
    return declaration;
}

s_gpu_pipeline *make_pipeline(const Pair &pair, const s_xenos_vertex_declaration *declaration, uint32_t topology)
{
    s_gpu_graphics_state state;
    gpu_graphics_state_default(&state, k_gpu_format_r8g8b8a8_unorm, gpu_caps(g_gpu)->depth_stencil_format);
    state.topology = topology;
    state.color_attachment_count = 2;
    state.color_formats[1] = state.color_formats[0];
    state.blend[1] = state.blend[0];
    return gpu_pack_graphics_pipeline(g_gpu, g_pack, pair.vertex.index, pair.pixel.index, declaration, &state);
}

void begin_pass()
{
    s_gpu_clear clear = {};
    clear.flags = k_gpu_clear_color | k_gpu_clear_depth | k_gpu_clear_stencil;
    clear.color_mask = 3;
    clear.depth = 1.0f;
    gpu_cmd_begin_rendering(g_gpu, g_fixtures.colors, 2, g_fixtures.depth, &clear);
}

void draw(const Pair &pair, s_gpu_pipeline *pipeline, const s_xenos_vertex_declaration &declaration,
          uint32_t extra_stride)
{
    gpu_cmd_bind_pipeline(g_gpu, pipeline);
    bind_stage(pipeline, 0, pair.vertex);
    bind_stage(pipeline, 1, pair.pixel);
    const uint32_t streams = gpu_pipeline_vertex_streams(g_gpu, pipeline);
    for (uint32_t s = 0; s < XENOS_VERTEX_MAX_STREAMS; s++)
        if ((streams & (1u << s)) != 0)
            gpu_cmd_bind_vertex_buffer(g_gpu, s, g_fixtures.buffer, 0, declaration.stream_size[s] + extra_stride);
    gpu_cmd_set_viewport(g_gpu, 0, 0, k_target_size, k_target_size, 0, 1);
    gpu_cmd_set_scissor(g_gpu, 0, 0, k_target_size, k_target_size);
    gpu_cmd_draw(g_gpu, 3, 1, 0, 0);
}

struct Drawable {
    Pair pair;
    s_xenos_vertex_declaration declaration;
    s_gpu_pipeline *pipeline;
};

bool takes_a_buffer_length(const Shader &shader)
{
    size_t bytes = 0;
    const uint32_t *code = shader_pack_module_code(g_pack, shader.info.module_index, &bytes);
    const size_t words = code != nullptr ? bytes / sizeof(uint32_t) : 0;
    for (size_t at = k_spirv_header_words; at < words && (code[at] >> 16) != 0; at += code[at] >> 16)
        if ((code[at] & 0xffff) == k_spirv_op_array_length)
            return true;
    return false;
}

void expect_refused_only_for_a_buffer_length(const Pair &pair, const s_gpu_pipeline *pipeline)
{
    const bool is_undrawable = takes_a_buffer_length(pair.vertex) || takes_a_buffer_length(pair.pixel);
    const std::string name = std::string(pair.vertex.info.name) + " / " + pair.pixel.info.name;
    expect((pipeline == nullptr) == is_undrawable,
           name + (is_undrawable ? " takes a buffer's length, which Metal cannot draw with: it is refused"
                                 : " has a pipeline with the declaration its vertex type chooses"));
}

std::vector<Drawable> make_drawables()
{
    std::vector<Drawable> drawables;
    uint32_t refused = 0;
    for (const Pair &pair : same_name_pairs())
        @autoreleasepool {
            Drawable drawable = {pair, chosen_declaration(pair.vertex), nullptr};
            drawable.pipeline = make_pipeline(pair, nullptr, k_gpu_topology_triangle_list);
            expect_refused_only_for_a_buffer_length(pair, drawable.pipeline);
            if (drawable.pipeline != nullptr)
                drawables.push_back(drawable);
            else
                refused++;
        }
    printf("%zu pipelines made, %u refused\n", drawables.size(), refused);
    expect(!drawables.empty(), "the pack has pipelines");
    expect(logged("a module of a shape Metal cannot draw with") == refused, "each refusal is logged with that reason");
    return drawables;
}

void draw_all(const std::vector<Drawable> &drawables, uint32_t frames)
{
    for (uint32_t frame = 0; frame < frames; frame++) {
        expect(gpu_frame_begin(g_gpu) == k_gpu_ok, "a frame begins");
        begin_pass();
        for (const Drawable &d : drawables)
            draw(d.pair, d.pipeline, d.declaration, 0);
        gpu_cmd_end_rendering(g_gpu);
        expect(gpu_frame_end(g_gpu, 1) == k_gpu_ok, "a frame ends");
    }
}

void draw_empty_frames_until_stats(uint32_t frames_done)
{
    for (uint32_t frame = frames_done; frame < k_frames_of_stats - 1; frame++) {
        gpu_frame_begin(g_gpu);
        gpu_frame_end(g_gpu, 1);
    }
}

std::set<uint32_t> tessellation_modules()
{
    std::set<uint32_t> modules;
    for (uint32_t stage : {k_shader_pack_stage_hull, k_shader_pack_stage_domain})
        for (const Shader &shader : shaders_of(stage))
            modules.insert(shader.info.module_index);
    return modules;
}

void test_modules()
{
    const std::set<uint32_t> tessellation = tessellation_modules();
    uint32_t missing = 0;
    for (uint32_t i = 0; i < shader_pack_module_count(g_pack); i++) {
        if (gpu_pack_shader_module(g_gpu, g_pack, i, nullptr) != GPU_NULL_HANDLE)
            continue;
        missing++;
        expect(tessellation.count(i) == 1,
               "module " + std::to_string(i) + " has no handle, so it is a hull or domain shader's");
    }
    printf("%u modules, %u without a handle\n", shader_pack_module_count(g_pack), missing);
}

void test_draws_and_stats(const std::vector<Drawable> &drawables)
{
    draw_empty_frames_until_stats(0);
    draw_all(drawables, 1);
    char stats[100];
    snprintf(stats, sizeof(stats), "version 2: %zu draws, 0 refused, 0 waiting", drawables.size());
    expect(logged(stats) == 1, std::string("the stats line says ") + stats);
}

void test_wrong_stride_is_skipped(const std::vector<Drawable> &drawables)
{
    const Drawable *reader = nullptr;
    for (const Drawable &d : drawables)
        if (gpu_pipeline_vertex_streams(g_gpu, d.pipeline) != 0)
            reader = &d;
    if (!expect(reader != nullptr, "a pipeline that reads a stream"))
        return;
    gpu_frame_begin(g_gpu);
    begin_pass();
    draw(reader->pair, reader->pipeline, reader->declaration, 4);
    draw(reader->pair, reader->pipeline, reader->declaration, 4);
    gpu_cmd_end_rendering(g_gpu);
    gpu_frame_end(g_gpu, 1);
    expect(logged("(skipped)") == 1, "a wrong stride is logged once");
}

void test_points(const std::vector<Drawable> &drawables)
{
    std::vector<Drawable> points;
    for (const Drawable &d : drawables) {
        const bool writes_point_size = strcmp(d.pair.vertex.info.name, "loading_sparks") == 0;
        if (!writes_point_size && &d != &drawables.front())
            continue;
        s_gpu_pipeline *pipeline = make_pipeline(d.pair, &d.declaration, k_gpu_topology_point_list);
        if (!expect(pipeline != nullptr, std::string("a point list pipeline of ") + d.pair.vertex.info.name))
            continue;
        expect(gpu_pipeline_vertex_streams(g_gpu, pipeline) == gpu_pipeline_vertex_streams(g_gpu, d.pipeline),
               std::string(d.pair.vertex.info.name) + " reads the same streams with a given declaration");
        points.push_back({d.pair, d.declaration, pipeline});
    }
    expect(points.size() == 2, "a shader with a point size and one without draw points");
    draw_all(points, 1);
    for (const Drawable &d : points)
        gpu_pipeline_destroy(g_gpu, d.pipeline);
}

void test_kernels()
{
    for (const Shader &kernel : shaders_of(k_shader_pack_stage_compute)) {
        s_gpu_pipeline *pipeline = gpu_pack_compute_pipeline(g_gpu, g_pack, kernel.index);
        if (!expect(pipeline != nullptr, std::string("a compute pipeline of ") + kernel.info.name))
            continue;
        gpu_frame_begin(g_gpu);
        gpu_cmd_bind_pipeline(g_gpu, pipeline);
        bind_stage(pipeline, 0, kernel);
        gpu_cmd_dispatch(g_gpu, 1, 1, 1);
        gpu_frame_end(g_gpu, 1);
        gpu_pipeline_destroy(g_gpu, pipeline);
    }
}

void keep_log(void *, const char *text)
{
    static std::mutex s_lock;
    std::lock_guard<std::mutex> guard(s_lock);
    g_log.push_back(text);
    printf("%s", text);
}

bool open_backend(const char *pack_path)
{
    g_pack = shader_pack_open(pack_path);
    if (!expect(g_pack != nullptr, "the pack opens"))
        return false;
    s_gpu_backend_create_info info = {};
    info.device_index = -1;
    info.log = keep_log;
    info.shader_abi = SHADER_PACK_VERSION;
    return expect(metal_gpu_backend_create(&info, &g_gpu) == k_gpu_ok, "the backend is made");
}

}

int main(int, char **argv)
{
    setvbuf(stdout, nullptr, _IOLBF, 0);
    @autoreleasepool {
        if (open_backend(argv[1])) {
            make_fixtures();
            test_modules();
            const std::vector<Drawable> drawables = make_drawables();
            test_draws_and_stats(drawables);
            test_wrong_stride_is_skipped(drawables);
            test_points(drawables);
            test_kernels();
            expect(logged(" failed: ") == 0, "no frame failed on the GPU");
            expect(logged("does not fit") == 0, "every binding fits its group");
            for (const Drawable &d : drawables)
                gpu_pipeline_destroy(g_gpu, d.pipeline);
            gpu_wait_idle(g_gpu);
            gpu_backend_destroy(g_gpu);
        }
    }
    printf("%u checks, %u failures\n", g_checks, g_failures);
    return g_failures == 0 ? 0 : 1;
}
