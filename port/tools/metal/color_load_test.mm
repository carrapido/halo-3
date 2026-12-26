#include "../../sdk/d3d/gpu_device.cpp"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <algorithm>
#include <memory>
#include <mutex>
#include <stdio.h>
#include <string>
#include <vector>

#include "../../sdk/d3d/metal_bind.h"
#include "../../sdk/d3d/metal_internal.h"

static std::vector<std::string> g_log;
static std::mutex g_log_lock;

static void keep_log_line(const char *text)
{
    std::lock_guard<std::mutex> guard(g_log_lock);
    g_log.push_back(text);
}

extern "C" {
int port_window_is_focused(void) { return 1; }
void port_write_error(const char *text) { keep_log_line(text); }
unsigned long port_config_revision(void) { return 0; }
unsigned int PORT_MS_ABI port_config_anisotropy(void) { return 0; }
uint32_t PORT_MS_ABI GetCurrentThreadId(void) { return 1; }
}

namespace color_load_test {

constexpr char k_switch[] = "HALO3_METAL_COLOR_LOAD";
constexpr uint32_t k_size = 256;
constexpr uint32_t k_trace_period = 2;
constexpr uint32_t k_gamma = 0x3fu << 9;
constexpr uint32_t k_depth_24_8 = 22;
constexpr int k_cleared_corner[4] = {0, 0, 8, 8};
constexpr float k_cleared_color[4] = {0.25f, 0.5f, 0.75f, 1.0f};

uint32_t g_checks, g_failures;

bool expect(bool holds, const std::string &what)
{
    g_checks++;
    g_failures += holds ? 0u : 1u;
    printf("%s %s\n", holds ? "ok  " : "FAIL", what.c_str());
    return holds;
}

struct Outcome {
    std::vector<uint8_t> pixels;
    std::vector<uint8_t> also;
    std::vector<std::string> passes;
    bool target_became_writable_by_kernels = false;
};

bool says(const std::string &line, const std::string &words) { return line.find(words) != std::string::npos; }

size_t passes_saying(const Outcome &outcome, const std::string &words)
{
    return (size_t)std::count_if(outcome.passes.begin(), outcome.passes.end(),
                                 [&](const std::string &line) { return says(line, words); });
}

size_t kernel_conversions(const Outcome &outcome)
{
    return (size_t)std::count_if(outcome.passes.begin(), outcome.passes.end(), [](const std::string &line) {
        return says(line, " compute") && says(line, "h3_pwl_");
    });
}

size_t copies(const Outcome &outcome) { return passes_saying(outcome, " copy "); }

std::string size_text(uint32_t size) { return " " + std::to_string(size) + "x" + std::to_string(size) + " "; }

std::string in_pass_load(const std::string &how, const char *from, const char *to)
{
    return " h3_load_" + how + size_text(k_size) + from + " to " + to;
}

std::string first_difference(const std::vector<uint8_t> &a, const std::vector<uint8_t> &b)
{
    if (a.size() != b.size())
        return "sizes " + std::to_string(a.size()) + " and " + std::to_string(b.size());
    size_t differing = 0, first = a.size();
    for (size_t i = 0; i < a.size(); i++)
        if (a[i] != b[i] && differing++ == 0)
            first = i;
    return std::to_string(differing) + " of " + std::to_string(a.size()) + " bytes differ, the first at " +
           std::to_string(first);
}

void expect_same_pixels(const std::vector<uint8_t> &loaded, const std::vector<uint8_t> &reference, const std::string &what)
{
    if (!expect(!reference.empty() && loaded == reference, what))
        printf("     %s\n", first_difference(loaded, reference).c_str());
}

void print_passes(const Outcome &outcome)
{
    for (const std::string &line : outcome.passes)
        printf("     %s", line.c_str());
}

void end_frame()
{
    finish_frame();
    const MetalBackend &backend = metal(g_gpu);
    for (uint32_t waited = 0; waited < 5000 && backend.completed_serial.load() < backend.frame_serial; waited++)
        [NSThread sleepForTimeInterval:0.001];
}

void begin_traced_frame()
{
    while ((metal(g_gpu).frame_serial + 1) % k_trace_period != 0) {
        begin_frame();
        end_frame();
    }
    {
        std::lock_guard<std::mutex> guard(g_log_lock);
        g_log.clear();
    }
    begin_frame();
}

std::vector<std::string> passes_of_traced_frame()
{
    std::lock_guard<std::mutex> guard(g_log_lock);
    std::vector<std::string> passes;
    for (const std::string &line : g_log)
        if (line.compare(0, 9, "gpass:   ") == 0)
            passes.push_back(line);
    return passes;
}

std::vector<std::unique_ptr<s_port_gpu_surface>> g_surfaces_never_reused;

const s_port_gpu_surface &make_surface(uint32_t d3d_format, uint32_t logical_target, uint32_t size, bool is_depth = false)
{
    g_surfaces_never_reused.emplace_back(new s_port_gpu_surface{});
    s_port_gpu_surface &surface = *g_surfaces_never_reused.back();
    surface.key = &surface;
    surface.width = surface.height = size;
    surface.d3d_format = d3d_format;
    surface.logical_target = logical_target;
    surface.depth = is_depth ? 1u : 0u;
    return surface;
}

uint32_t new_logical_target()
{
    static uint32_t last = 1000;
    return ++last;
}

void bind(const s_port_gpu_surface *first, const s_port_gpu_surface *second = nullptr,
          const s_port_gpu_surface *depth = nullptr)
{
    port_gpu_set_render_target(0, first);
    port_gpu_set_render_target(1, second);
    port_gpu_set_depth_stencil(depth);
}

struct ResolvedTexture {
    s_port_gpu_texture header = {};
    std::vector<uint8_t> memory;
};

std::vector<std::unique_ptr<ResolvedTexture>> g_textures_never_reused;

const s_port_gpu_texture &make_texture(uint32_t d3d_format)
{
    g_textures_never_reused.emplace_back(new ResolvedTexture{});
    ResolvedTexture &texture = *g_textures_never_reused.back();
    texture.memory.resize(16);
    texture.header.key = &texture;
    texture.header.source.base = texture.memory.data();
    texture.header.source.desc.d3d_format = d3d_format;
    texture.header.source.desc.dimension = k_xenos_dimension_2d;
    texture.header.source.desc.width = texture.header.source.desc.height = k_size;
    texture.header.source.desc.depth = texture.header.source.desc.levels = 1;
    return texture.header;
}

void draw_into(const s_port_gpu_surface &surface, const std::vector<uint8_t> &texels)
{
    s_target_entry *target = target_for(&surface);
    s_gpu_image_region region = {};
    region.layer_count = region.depth = 1;
    region.width = target->host_width;
    region.height = target->host_height;
    gpu_image_upload(g_gpu, target->image, &region, 1, texels.data(), (uint32_t)texels.size());
    logical_written(target);
}

void clear_corner(uint32_t targets = 1)
{
    port_gpu_clear(targets, k_cleared_color, 1.0f, 0, k_cleared_corner, 1);
}

void resolve_into(const s_port_gpu_texture &texture)
{
    port_gpu_resolve(0, 0, nullptr, &texture, 0, 0, 0, 0, nullptr, 1.0f, 0);
}

struct Readback {
    s_gpu_buffer *buffer = nullptr;
    uint32_t bytes = 0;
};

Readback record_readback_of(s_gpu_image *image)
{
    s_gpu_image_desc desc = {};
    gpu_image_get_desc(g_gpu, image, &desc);
    const uint32_t texel_bytes = desc.format == gpu_caps(g_gpu)->depth_stencil_format
                                     ? (uint32_t)sizeof(float)
                                     : metal_format_info(desc.format).bytes_per_block;
    Readback readback;
    readback.bytes = desc.width * desc.height * texel_bytes;
    readback.buffer = gpu_buffer_create(g_gpu, readback.bytes, k_gpu_buffer_transfer_dst, k_gpu_memory_readback);
    end_pass();
    gpu_cmd_copy_image_to_buffer(g_gpu, image, 0, 0, 0, 0, desc.width, desc.height, readback.buffer, 0);
    return readback;
}

std::vector<uint8_t> pixels_of(const Readback &readback)
{
    const uint8_t *pixels = (const uint8_t *)gpu_buffer_mapped(g_gpu, readback.buffer);
    const std::vector<uint8_t> copy(pixels, pixels + readback.bytes);
    gpu_buffer_destroy(g_gpu, readback.buffer);
    return copy;
}

std::vector<uint8_t> pixels_after_the_frame(s_gpu_image *image)
{
    begin_frame();
    const Readback readback = record_readback_of(image);
    end_frame();
    return pixels_of(readback);
}

Outcome finish_scene(const s_port_gpu_surface &surface)
{
    end_pass();
    end_frame();
    Outcome outcome;
    outcome.passes = passes_of_traced_frame();
    s_gpu_image *image = target_for(&surface)->image;
    s_gpu_image_desc desc = {};
    gpu_image_get_desc(g_gpu, image, &desc);
    outcome.target_became_writable_by_kernels = (desc.usage & k_gpu_image_storage) != 0;
    outcome.pixels = pixels_after_the_frame(image);
    return outcome;
}

std::vector<uint8_t> every_gamma_code()
{
    std::vector<uint8_t> texels(k_size * k_size * 4);
    for (uint32_t y = 0; y < k_size; y++)
        for (uint32_t x = 0; x < k_size; x++) {
            uint8_t *texel = &texels[(y * k_size + x) * 4];
            texel[0] = (uint8_t)x;
            texel[1] = (uint8_t)(255 - x);
            texel[2] = (uint8_t)(x + y);
            texel[3] = (uint8_t)y;
        }
    return texels;
}

std::vector<uint8_t> every_16_bit_value()
{
    std::vector<uint16_t> values;
    for (uint32_t i = 0; i < k_size * k_size; i++)
        for (uint32_t channel = 0; channel < 4; channel++)
            values.push_back((uint16_t)(i + channel * 0x1357u));
    const uint8_t *bytes = (const uint8_t *)values.data();
    return std::vector<uint8_t>(bytes, bytes + values.size() * 2);
}

using Scene = Outcome (*)();

Outcome with_switch(const char *value, Scene scene)
{
    if (value != nullptr)
        setenv(k_switch, value, 1);
    else
        unsetenv(k_switch);
    const Outcome outcome = scene();
    unsetenv(k_switch);
    return outcome;
}

struct GammaPair {
    const s_port_gpu_surface &codes, &linear;
};

GammaPair two_views_of_one_target()
{
    const uint32_t logical_target = new_logical_target();
    return {make_surface(k_xenos_format_8_8_8_8, logical_target, k_size),
            make_surface(k_xenos_format_8_8_8_8 | k_gamma, logical_target, k_size)};
}

Outcome codes_drawn_over_as_linear()
{
    const GammaPair views = two_views_of_one_target();
    draw_into(views.codes, every_gamma_code());
    begin_traced_frame();
    bind(&views.linear);
    clear_corner();
    return finish_scene(views.linear);
}

Outcome linear_drawn_over_as_codes()
{
    const GammaPair views = two_views_of_one_target();
    draw_into(views.linear, every_16_bit_value());
    begin_traced_frame();
    bind(&views.codes);
    clear_corner();
    return finish_scene(views.codes);
}

void test_conversion_inside_the_pass(Scene scene, const std::string &how, const char *from, const char *to)
{
    const Outcome kernel = with_switch("0", scene), loaded = with_switch(nullptr, scene);
    print_passes(loaded);
    expect(kernel_conversions(kernel) == 1, how + ": switched off, the kernel converts");
    expect(kernel_conversions(loaded) == 0, how + ": no kernel converts");
    expect(passes_saying(loaded, in_pass_load(how, from, to)) == 1 && passes_saying(loaded, "[dont_care/store]") == 1,
           how + ": the pass that uses the target loads nothing and draws the converted pixels first");
    expect(loaded.passes.size() == 1, how + ": nothing else is recorded");
    expect(!loaded.target_became_writable_by_kernels, how + ": the target stays without storage use");
    expect_same_pixels(loaded.pixels, kernel.pixels, how + ": the pixels are the kernel's, bit for bit");
}

Outcome drawn_as_codes_linear_and_codes_again()
{
    const GammaPair views = two_views_of_one_target();
    draw_into(views.codes, every_gamma_code());
    begin_traced_frame();
    bind(&views.linear);
    clear_corner();
    bind(&views.codes);
    clear_corner();
    return finish_scene(views.codes);
}

void test_round_trip_keeps_every_code()
{
    const Outcome loaded = with_switch(nullptr, drawn_as_codes_linear_and_codes_again);
    std::vector<uint8_t> expected = every_gamma_code();
    for (uint32_t y = 0; y < 8; y++)
        memcpy(&expected[y * k_size * 4], &loaded.pixels[y * k_size * 4], 8 * 4);
    expect(kernel_conversions(loaded) == 0, "round trip: no kernel converts");
    expect_same_pixels(loaded.pixels, expected, "round trip: every code comes back outside the cleared corner");
}

uint32_t g_snapshot_format;
std::vector<uint8_t> g_snapshot_texels;

Outcome drawn_over_after_a_resolve()
{
    const s_port_gpu_surface &surface = make_surface(g_snapshot_format, new_logical_target(), k_size);
    const s_port_gpu_texture &texture = make_texture(g_snapshot_format);
    draw_into(surface, g_snapshot_texels);
    begin_traced_frame();
    bind(&surface);
    resolve_into(texture);
    clear_corner();
    Outcome outcome = finish_scene(surface);
    outcome.also = pixels_after_the_frame(texture_entry(texture.key, false)->image);
    return outcome;
}

void test_snapshot_restored_inside_the_pass(uint32_t d3d_format, const std::vector<uint8_t> &texels, const char *format)
{
    g_snapshot_format = d3d_format;
    g_snapshot_texels = texels;
    const std::string name = std::string("snapshot ") + format + ": ";
    const Outcome copied = with_switch("0", drawn_over_after_a_resolve);
    const Outcome loaded = with_switch(nullptr, drawn_over_after_a_resolve);
    print_passes(loaded);
    expect(copies(copied) == 1, name + "switched off, the pixels are copied back");
    expect(copies(loaded) == 0 && passes_saying(loaded, in_pass_load("copy", format, format)) == 1 &&
               passes_saying(loaded, "[dont_care/store]") == 1,
           name + "the pass that uses the target draws the pixels back instead");
    expect_same_pixels(loaded.pixels, copied.pixels, name + "the pixels are the copy's, bit for bit");
    expect_same_pixels(loaded.also, texels, name + "the resolved texture keeps its pixels");
}

Outcome resolved_then_drawn_over_through_a_second_surface()
{
    const uint32_t logical_target = new_logical_target();
    const s_port_gpu_surface &drawn = make_surface(k_xenos_format_8_8_8_8 | k_gamma, logical_target, k_size);
    const s_port_gpu_surface &second = make_surface(k_xenos_format_8_8_8_8 | k_gamma, logical_target, k_size);
    const s_port_gpu_texture &texture = make_texture(k_xenos_format_8_8_8_8 | k_gamma);
    draw_into(drawn, every_16_bit_value());
    begin_traced_frame();
    bind(&drawn);
    resolve_into(texture);
    bind(&second);
    clear_corner();
    Outcome outcome = finish_scene(second);
    outcome.also = pixels_after_the_frame(texture_entry(texture.key, false)->image);
    return outcome;
}

void test_pixels_lent_to_a_texture_reach_a_second_surface()
{
    const Outcome copied = with_switch("0", resolved_then_drawn_over_through_a_second_surface);
    const Outcome loaded = with_switch(nullptr, resolved_then_drawn_over_through_a_second_surface);
    print_passes(loaded);
    expect(copies(copied) == 1, "second surface: switched off, the pixels are copied");
    expect(copies(loaded) == 0 && passes_saying(loaded, " h3_load_copy") == 1,
           "second surface: the pass that uses it draws the pixels instead");
    expect_same_pixels(loaded.pixels, copied.pixels, "second surface: the pixels are the copy's, bit for bit");
    expect_same_pixels(loaded.also, every_16_bit_value(), "second surface: the resolved texture keeps its pixels");
}

Outcome drawn_through_two_surfaces()
{
    const uint32_t logical_target = new_logical_target();
    const s_port_gpu_surface &drawn = make_surface(k_xenos_format_8_8_8_8 | k_gamma, logical_target, k_size);
    const s_port_gpu_surface &second = make_surface(k_xenos_format_8_8_8_8 | k_gamma, logical_target, k_size);
    draw_into(drawn, every_16_bit_value());
    begin_traced_frame();
    bind(&second);
    clear_corner();
    return finish_scene(second);
}

void test_surfaces_that_can_swap_images_still_do()
{
    const Outcome kernel = with_switch("0", drawn_through_two_surfaces);
    const Outcome swapped = with_switch(nullptr, drawn_through_two_surfaces);
    expect(copies(swapped) == 0 && passes_saying(swapped, "h3_load_") == 0, "two alike surfaces: the images are swapped");
    expect_same_pixels(swapped.pixels, kernel.pixels, "two alike surfaces: the pixels do not change");
}

void test_snapshot_of_another_format_is_copied()
{
    g_snapshot_format = k_xenos_format_16_16_float;
    g_snapshot_texels.assign(k_size * k_size * 4, 0x3c);
    const Outcome outcome = with_switch(nullptr, drawn_over_after_a_resolve);
    expect(copies(outcome) == 1 && passes_saying(outcome, "h3_load_") == 0,
           "a snapshot of a format the pass cannot restore bit for bit is copied as before");
}

void test_half_float_snapshot_is_copied_with_its_nans()
{
    g_snapshot_format = k_xenos_format_16_16_16_16_float;
    g_snapshot_texels = every_16_bit_value();
    const Outcome copied = with_switch("0", drawn_over_after_a_resolve);
    const Outcome outcome = with_switch(nullptr, drawn_over_after_a_resolve);
    expect(copies(outcome) == 1 && passes_saying(outcome, "h3_load_") == 0,
           "a half-float snapshot is copied as before: a draw would not keep the bits of a NaN");
    expect_same_pixels(outcome.pixels, copied.pixels, "half-float snapshot: every bit pattern is the copy's");
}

const char k_blended_shaders[] = R"(
#include <metal_stdlib>
using namespace metal;
vertex float4 half_screen(uint id [[vertex_id]])
{
    return float4(id == 1 ? 1.0 : -1.0, id == 2 ? 1.0 : -1.0, 0.5, 1.0);
}
fragment float4 half_grey() { return float4(0.5, 0.25, 0.125, 0.5); }
)";

const s_gpu_pipeline *blended_pipeline()
{
    static MetalPipeline pipeline;
    if (pipeline.render == nil) {
        id<MTLDevice> device = metal(g_gpu).device;
        id<MTLLibrary> library = [device newLibraryWithSource:@(k_blended_shaders) options:nil error:nil];
        MTLRenderPipelineDescriptor *descriptor = [MTLRenderPipelineDescriptor new];
        descriptor.vertexFunction = [library newFunctionWithName:@"half_screen"];
        descriptor.fragmentFunction = [library newFunctionWithName:@"half_grey"];
        MTLRenderPipelineColorAttachmentDescriptor *color = descriptor.colorAttachments[0];
        color.pixelFormat = MTLPixelFormatRGBA16Unorm;
        color.blendingEnabled = YES;
        color.sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
        color.destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        color.writeMask = MTLColorWriteMaskRed | MTLColorWriteMaskGreen;
        descriptor.depthAttachmentPixelFormat = descriptor.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
        pipeline.render = [device newRenderPipelineStateWithDescriptor:descriptor error:nil];
        pipeline.depth_bias = 1.0f;
        expect(pipeline.render != nil, "the blended pipeline is made");
    }
    return reinterpret_cast<const s_gpu_pipeline *>(&pipeline);
}

Outcome blended_over_codes_with_depth()
{
    const GammaPair views = two_views_of_one_target();
    const s_port_gpu_surface &depth = make_surface(k_depth_24_8, new_logical_target(), k_size, true);
    const s_gpu_pipeline *pipeline = blended_pipeline();
    draw_into(views.codes, every_gamma_code());
    begin_traced_frame();
    bind(&views.linear, nullptr, &depth);
    port_gpu_clear(PORT_GPU_CLEAR_ZBUFFER | PORT_GPU_CLEAR_STENCIL, nullptr, 0.75f, 0, nullptr, 0);
    clear_corner();
    gpu_cmd_set_scissor(g_gpu, 16, 16, 100, 100);
    gpu_cmd_bind_pipeline(g_gpu, pipeline);
    gpu_cmd_draw(g_gpu, 3, 1, 0, 0);
    end_pass();
    const Readback depth_readback = record_readback_of(target_for(&depth)->image);
    Outcome outcome = finish_scene(views.linear);
    outcome.also = pixels_of(depth_readback);
    return outcome;
}

void test_draws_after_the_load_keep_their_state()
{
    const Outcome kernel = with_switch("0", blended_over_codes_with_depth);
    const Outcome loaded = with_switch(nullptr, blended_over_codes_with_depth);
    expect(kernel_conversions(kernel) == 1 && kernel_conversions(loaded) == 0,
           "blended draw with depth: converted inside the pass");
    expect_same_pixels(loaded.pixels, kernel.pixels,
                       "blended draw with depth: blending, write mask and scissor act on the converted pixels only");
    expect_same_pixels(loaded.also, kernel.also, "blended draw with depth: the depth buffer is the same");
    expect(loaded.pixels != with_switch(nullptr, codes_drawn_over_as_linear).pixels,
           "blended draw with depth: the draw is visible");
}

Outcome drawn_in_the_second_slot()
{
    const GammaPair views = two_views_of_one_target();
    const s_port_gpu_surface &first = make_surface(k_xenos_format_8_8_8_8, new_logical_target(), k_size);
    draw_into(first, every_gamma_code());
    draw_into(views.codes, every_gamma_code());
    begin_traced_frame();
    bind(&first, &views.linear);
    clear_corner(2);
    Outcome outcome = finish_scene(views.linear);
    outcome.also = pixels_after_the_frame(target_for(&first)->image);
    return outcome;
}

void test_other_slots_are_left_alone()
{
    const Outcome kernel = with_switch("0", drawn_in_the_second_slot);
    const Outcome loaded = with_switch(nullptr, drawn_in_the_second_slot);
    expect(kernel_conversions(loaded) == 0 &&
               passes_saying(loaded, " b8g8r8a8_unorm[load/store] r16g16b16a16_unorm[dont_care/store]") == 1,
           "second slot: only the converted target is not loaded");
    expect_same_pixels(loaded.pixels, kernel.pixels, "second slot: the pixels are the kernel's, bit for bit");
    expect_same_pixels(loaded.also, every_gamma_code(), "second slot: the first slot keeps its pixels");
}

Outcome pass_ended_before_its_first_draw()
{
    const GammaPair views = two_views_of_one_target();
    draw_into(views.codes, every_gamma_code());
    begin_traced_frame();
    bind(&views.linear);
    ensure_pass(false, 1);
    return finish_scene(views.linear);
}

void test_pass_without_draws_keeps_the_contents()
{
    const Outcome kernel = with_switch("0", pass_ended_before_its_first_draw);
    const Outcome loaded = with_switch(nullptr, pass_ended_before_its_first_draw);
    expect(kernel_conversions(loaded) == 0, "a pass ended before its first draw: converted inside the pass");
    expect_same_pixels(loaded.pixels, kernel.pixels, "a pass ended before its first draw: the converted pixels are kept");
}

Outcome logically_cleared_and_drawn_over()
{
    const GammaPair views = two_views_of_one_target();
    const int top_half[4] = {0, 0, (int)k_size, (int)k_size / 2};
    draw_into(views.codes, every_gamma_code());
    begin_traced_frame();
    bind(&views.linear);
    port_gpu_clear_logical_targets(1, k_cleared_color, 1.0f, 0, top_half);
    clear_corner();
    return finish_scene(views.linear);
}

Outcome drawn_beside_a_smaller_target()
{
    const GammaPair views = two_views_of_one_target();
    const s_port_gpu_surface &smaller = make_surface(k_xenos_format_8_8_8_8, new_logical_target(), k_size / 2);
    draw_into(views.codes, every_gamma_code());
    begin_traced_frame();
    bind(&views.linear, &smaller);
    clear_corner(3);
    return finish_scene(views.linear);
}

Outcome drawn_with_the_depth_view_of_the_same_target()
{
    const GammaPair views = two_views_of_one_target();
    const s_port_gpu_surface &depth = make_surface(k_depth_24_8, views.linear.logical_target, k_size, true);
    draw_into(views.codes, every_gamma_code());
    begin_traced_frame();
    bind(&views.linear, nullptr, &depth);
    clear_corner();
    return finish_scene(views.linear);
}

Outcome drawn_inside_an_occlusion_query()
{
    static const int query = 0;
    const GammaPair views = two_views_of_one_target();
    draw_into(views.codes, every_gamma_code());
    begin_traced_frame();
    bind(&views.linear);
    port_gpu_query_begin(&query, 0);
    clear_corner();
    port_gpu_query_end(&query);
    return finish_scene(views.linear);
}

Outcome resolved_through_the_other_view()
{
    const GammaPair views = two_views_of_one_target();
    const s_port_gpu_texture &texture = make_texture(k_xenos_format_8_8_8_8 | k_gamma);
    draw_into(views.codes, every_gamma_code());
    begin_traced_frame();
    bind(&views.linear);
    resolve_into(texture);
    Outcome outcome = finish_scene(views.linear);
    outcome.pixels = pixels_after_the_frame(texture_entry(texture.key, false)->image);
    return outcome;
}

void test_the_kernel_stays_the_fallback(Scene scene, const std::string &when)
{
    const Outcome kernel = with_switch("0", scene), fallback = with_switch(nullptr, scene);
    print_passes(fallback);
    expect(kernel_conversions(fallback) == 1 && passes_saying(fallback, "h3_load_") == 0, when + ": the kernel converts");
    expect(fallback.passes.size() == kernel.passes.size(), when + ": the passes are those of the kernel path");
    expect_same_pixels(fallback.pixels, kernel.pixels, when + ": the pixels do not change");
}

void test_version_3_pack_loads_inside_the_pass_too()
{
    g_xenos = true;
    const Outcome kernel = with_switch("0", codes_drawn_over_as_linear);
    const Outcome unset = with_switch(nullptr, codes_drawn_over_as_linear);
    g_snapshot_format = k_xenos_format_8_8_8_8 | k_gamma;
    g_snapshot_texels = every_16_bit_value();
    const Outcome copied = with_switch("0", drawn_over_after_a_resolve);
    const Outcome snapshot = with_switch(nullptr, drawn_over_after_a_resolve);
    g_xenos = false;
    expect(kernel_conversions(kernel) == 1 && passes_saying(kernel, "h3_load_") == 0,
           "version 3 pack: the switch set to 0 leaves the conversion to the kernel");
    expect(kernel_conversions(unset) == 0 && passes_saying(unset, "h3_load_") == 1,
           "version 3 pack: the pass converts unless the switch asks otherwise");
    expect_same_pixels(unset.pixels, kernel.pixels, "version 3 pack: the pixels are the kernel's");
    expect(copies(copied) == 1 && passes_saying(copied, "h3_load_") == 0,
           "version 3 pack: the switch set to 0 copies a snapshot back");
    expect(copies(snapshot) == 0 && passes_saying(snapshot, " h3_load_copy") == 1,
           "version 3 pack: the pass draws a snapshot back unless the switch asks otherwise");
    expect_same_pixels(snapshot.pixels, copied.pixels, "version 3 pack: the pixels are the copy's");
}

void keep_backend_log(void *, const char *text) { keep_log_line(text); }

bool start_device()
{
    s_gpu_backend_create_info info = {};
    info.device_index = -1;
    info.log = keep_backend_log;
    info.shader_abi = SHADER_PACK_VERSION;
    if (!expect(metal_gpu_backend_create(&info, &g_gpu) == k_gpu_ok, "the Metal backend is made"))
        return false;
    g_started = 1;
    g_xenos = false;
    g_res_scale = 1;
    return expect(metal(g_gpu).pass_trace_period == k_trace_period, "the passes are traced");
}

void test_all()
{
    test_conversion_inside_the_pass(codes_drawn_over_as_linear, "pwl_decode", "b8g8r8a8_unorm", "r16g16b16a16_unorm");
    test_conversion_inside_the_pass(linear_drawn_over_as_codes, "pwl_encode", "r16g16b16a16_unorm", "b8g8r8a8_unorm");
    test_round_trip_keeps_every_code();
    test_snapshot_restored_inside_the_pass(k_xenos_format_8_8_8_8 | k_gamma, every_16_bit_value(), "r16g16b16a16_unorm");
    test_snapshot_restored_inside_the_pass(k_xenos_format_8_8_8_8, every_gamma_code(), "b8g8r8a8_unorm");
    test_snapshot_restored_inside_the_pass(k_xenos_format_2_10_10_10, every_gamma_code(), "a2b10g10r10_unorm");
    test_pixels_lent_to_a_texture_reach_a_second_surface();
    test_surfaces_that_can_swap_images_still_do();
    test_snapshot_of_another_format_is_copied();
    test_half_float_snapshot_is_copied_with_its_nans();
    test_draws_after_the_load_keep_their_state();
    test_other_slots_are_left_alone();
    test_pass_without_draws_keeps_the_contents();
    test_the_kernel_stays_the_fallback(logically_cleared_and_drawn_over, "a logical clear still to apply");
    test_the_kernel_stays_the_fallback(drawn_beside_a_smaller_target, "a smaller target in the pass");
    test_the_kernel_stays_the_fallback(drawn_with_the_depth_view_of_the_same_target, "a depth view of the same target");
    test_the_kernel_stays_the_fallback(drawn_inside_an_occlusion_query, "an open occlusion query");
    test_the_kernel_stays_the_fallback(resolved_through_the_other_view, "a resolve, with no pass to follow");
    test_version_3_pack_loads_inside_the_pass_too();
}

}

int main()
{
    using namespace color_load_test;
    setvbuf(stdout, nullptr, _IOLBF, 0);
    @autoreleasepool {
        if (start_device()) {
            test_all();
            gpu_wait_idle(g_gpu);
        }
    }
    printf("%u checks, %u failures\n", g_checks, g_failures);
    return g_failures == 0 ? 0 : 1;
}
