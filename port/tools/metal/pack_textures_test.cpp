#include <stdlib.h>

#include "../../sdk/d3d/xenos_vertex.h"
#include "synthetic_pack.h"
#include "tessellation_picture.h"

extern "C" int port_window_is_focused(void) { return 1; }

namespace {

constexpr uint32_t k_images = 2, k_first_image = 100, k_first_sampler = 200;
constexpr const char *k_shader = "textured";
constexpr Texel k_colors[k_images] = {{{1, 2, 3, 4}}, {{5, 6, 7, 8}}};

using WriteTextures = void (*)(gpu_bind_group group);

Checks g_checks;
Canvas g_canvas;
s_shader_pack *g_pack;
s_gpu_backend *g_gpu;
s_gpu_image *g_images[k_images];
gpu_sampler g_sampler;

const char k_vertex_msl[] = R"(
#include <metal_stdlib>
using namespace metal;

struct @_out
{
    float4 gl_Position [[position]];
};

vertex @_out @(uint gl_VertexIndex [[vertex_id]])
{
    @_out out = {};
    out.gl_Position = float4(float2((gl_VertexIndex << 1) & 2, gl_VertexIndex & 2) * 2.0 - 1.0, 0.5, 1.0);
    return out;
}
)";

const char k_fragment_msl[] = R"(
#include <metal_stdlib>
using namespace metal;

struct spvDescriptorSetBuffer1
{
    texture2d<float> first [[id(100)]];
    texture2d<float> second [[id(101)]];
    sampler nearest [[id(200)]];
};

struct @_out
{
    float4 out_var_SV_Target0 [[color(0)]];
    float4 out_var_SV_Target1 [[color(1)]];
};

fragment @_out @(constant spvDescriptorSetBuffer1& spvDescriptorSet1 [[buffer(1)]])
{
    @_out out = {};
    out.out_var_SV_Target0 = spvDescriptorSet1.first.sample(spvDescriptorSet1.nearest, float2(0.5));
    out.out_var_SV_Target1 = spvDescriptorSet1.second.sample(spvDescriptorSet1.nearest, float2(0.5));
    return out;
}
)";

void run(const std::string &work);
void open_pack(const std::string &work);
bool open_backend();
void print_log(void *, const char *text);
void make_textures();
s_gpu_pipeline *make_pipeline();
uint32_t shader_of(uint32_t stage);
void test_textures(s_gpu_pipeline *pipeline, WriteTextures write, const std::string &what);
Picture picture_of(s_gpu_pipeline *pipeline, WriteTextures write);
void write_one_by_one(gpu_bind_group group);
void write_together(gpu_bind_group group);

void run(const std::string &work)
{
    open_pack(work);
    if (!open_backend())
        return;
    make_textures();
    s_gpu_pipeline *pipeline = make_pipeline();
    if (!g_checks.expect(pipeline != nullptr, "a pipeline that reads two textures and a sampler"))
        return;
    test_textures(pipeline, write_one_by_one, "written one by one");
    test_textures(pipeline, write_together, "written together");
    gpu_pipeline_destroy(g_gpu, pipeline);
    gpu_wait_idle(g_gpu);
    gpu_backend_destroy(g_gpu);
}

void open_pack(const std::string &work)
{
    constexpr uint32_t k_template = k_shader_pack_kind_template, k_entry = k_shader_pack_entry_static_per_pixel;
    SyntheticPack pack;
    pack.add_shader({k_template, k_shader_pack_stage_vertex, k_entry, 0, k_shader,
                     pack.add_module(k_model_vertex, k_vertex_msl), {}});
    pack.add_shader({k_template, k_shader_pack_stage_pixel, k_entry, 0, k_shader,
                     pack.add_module(k_model_fragment, k_fragment_msl), {}});
    const std::string archive = work + "/textures.msl.pack";
    g_checks.expect(write_file(archive, pack.msl_archive()), "the archive is written");
    setenv("HALO3_METAL_MSL_ARCHIVE", archive.c_str(), 1);
    const Bytes file = pack.version_2();
    g_pack = shader_pack_open_memory(file.data(), file.size());
    g_checks.expect(g_pack != nullptr, std::string("the pack opens ") + shader_pack_last_error());
}

bool open_backend()
{
    s_gpu_backend_create_info info = {};
    info.device_index = -1;
    info.log = print_log;
    info.shader_abi = SHADER_PACK_VERSION;
    return g_checks.expect(metal_gpu_backend_create(&info, &g_gpu) == k_gpu_ok, "the backend is made");
}

void print_log(void *, const char *text) { printf("%s", text); }

void make_textures()
{
    g_canvas.make(g_gpu);
    s_gpu_image_desc desc = {};
    desc.view_type = k_gpu_view_2d;
    desc.format = k_picture_format;
    desc.width = desc.height = desc.depth = desc.mip_levels = desc.array_layers = 1;
    s_gpu_image_region region = {};
    region.layer_count = region.width = region.height = region.depth = 1;
    for (uint32_t i = 0; i < k_images; i++) {
        g_images[i] = gpu_image_create(g_gpu, &desc);
        g_checks.expect(gpu_image_upload(g_gpu, g_images[i], &region, 1, &k_colors[i], sizeof(k_colors[i])) == k_gpu_ok,
                        "a texture is filled");
    }
    s_gpu_sampler_desc sampler = {};
    g_sampler = gpu_sampler_create(g_gpu, &sampler);
}

s_gpu_pipeline *make_pipeline()
{
    s_gpu_graphics_state state;
    gpu_graphics_state_default(&state, k_picture_format, k_gpu_format_undefined);
    state.color_attachment_count = k_images;
    state.color_formats[1] = state.color_formats[0];
    state.blend[1] = state.blend[0];
    const s_xenos_vertex_declaration no_inputs = {};
    return gpu_pack_graphics_pipeline(g_gpu, g_pack, shader_of(k_shader_pack_stage_vertex),
                                      shader_of(k_shader_pack_stage_pixel), &no_inputs, &state);
}

uint32_t shader_of(uint32_t stage)
{
    return shader_pack_find(g_pack, k_shader_pack_kind_template, k_shader, k_shader_pack_entry_static_per_pixel, stage,
                            0);
}

void test_textures(s_gpu_pipeline *pipeline, WriteTextures write, const std::string &what)
{
    const Picture picture = picture_of(pipeline, write);
    for (uint32_t i = 0; i < k_images; i++) {
        const float *drawn = picture.target[i][0].value;
        char text[200];
        snprintf(text, sizeof(text), "texture %u %s reads %g %g %g %g", i, what.c_str(), drawn[0], drawn[1], drawn[2],
                 drawn[3]);
        g_checks.expect(memcmp(drawn, k_colors[i].value, sizeof(Texel)) == 0, text);
    }
}

Picture picture_of(s_gpu_pipeline *pipeline, WriteTextures write)
{
    s_gpu_clear clear = {};
    clear.flags = k_gpu_clear_color;
    clear.color_mask = (1u << k_images) - 1;
    gpu_frame_begin(g_gpu);
    gpu_cmd_begin_rendering(g_gpu, g_canvas.images, k_images, nullptr, &clear);
    gpu_cmd_set_viewport(g_gpu, 0, 0, k_picture_size, k_picture_size, 0, 1);
    gpu_cmd_set_scissor(g_gpu, 0, 0, k_picture_size, k_picture_size);
    const gpu_bind_group group =
        gpu_bind_group_allocate(g_gpu, gpu_pipeline_bind_layout(g_gpu, pipeline, 1), k_gpu_bind_frame);
    write(group);
    gpu_cmd_bind_pipeline(g_gpu, pipeline);
    gpu_cmd_bind_group(g_gpu, pipeline, 1, group);
    gpu_cmd_draw(g_gpu, 3, 1, 0, 0);
    gpu_cmd_end_rendering(g_gpu);
    g_canvas.copy_out(g_gpu);
    gpu_frame_end(g_gpu, 1);
    gpu_wait_idle(g_gpu);
    return g_canvas.read(g_gpu);
}

void write_one_by_one(gpu_bind_group group)
{
    for (uint32_t i = 0; i < k_images; i++)
        gpu_bind_write_image(g_gpu, group, k_first_image + i, 0, k_gpu_binding_sampled_image,
                             gpu_image_view(g_gpu, g_images[i]));
    gpu_bind_write_sampler(g_gpu, group, k_first_sampler, 0, g_sampler);
}

void write_together(gpu_bind_group group)
{
    const uint32_t bindings[] = {k_first_image, k_first_image + 1, k_first_sampler};
    const uint64_t handles[] = {(uint64_t)gpu_image_view(g_gpu, g_images[0]),
                                (uint64_t)gpu_image_view(g_gpu, g_images[1]), (uint64_t)g_sampler};
    gpu_bind_write_textures(g_gpu, group, 3, bindings, handles, k_first_sampler);
}

}

int main(int, char **argv)
{
    setvbuf(stdout, nullptr, _IOLBF, 0);
    run(argv[1]);
    return g_checks.exit_code();
}
