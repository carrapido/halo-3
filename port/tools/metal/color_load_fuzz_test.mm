#include "../../sdk/d3d/gpu_device.cpp"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <map>
#include <memory>
#include <mutex>
#include <random>
#include <stdio.h>
#include <string>
#include <vector>

#include "../../sdk/d3d/metal_bind.h"
#include "../../sdk/d3d/metal_internal.h"

static std::mutex g_log_lock;
static bool g_print_log;

static void keep_log_line(const char *text)
{
    std::lock_guard<std::mutex> guard(g_log_lock);
    if (g_print_log)
        fputs(text, stderr);
}

extern "C" {
int port_window_is_focused(void) { return 1; }
void port_write_error(const char *text) { keep_log_line(text); }
unsigned long port_config_revision(void) { return 0; }
unsigned int PORT_MS_ABI port_config_anisotropy(void) { return 0; }
uint32_t PORT_MS_ABI GetCurrentThreadId(void) { return 1; }
}

namespace color_load_fuzz {

constexpr uint32_t k_size = 48;
constexpr uint32_t k_small = 24;
constexpr uint32_t k_large = 80;
constexpr uint32_t k_gamma = 0x3fu << 9;
constexpr uint32_t k_depth_24_8 = 22;
constexpr uint32_t k_steps = 70;
constexpr uint32_t k_resolve_depth = 0x4;
constexpr uint32_t k_resolve_clears_color = 0x100;

uint32_t g_in_pass_loads, g_conversions, g_copies;
s_gpu_backend_ops g_counting_ops;
const s_gpu_backend_ops *g_real_ops;

void suspend_the_query()
{
    if (gpu_occlusion_active(g_gpu) && gpu_rendering(g_gpu, 0, 0))
        g_real_ops->cmd_end_rendering(g_gpu);
}

uint32_t count_convert(s_gpu_backend *gpu, s_gpu_image *from, s_gpu_image *to, uint32_t encode)
{
    g_conversions++;
    suspend_the_query();
    return g_real_ops->cmd_convert_pwl(gpu, from, to, encode);
}

void count_copy(s_gpu_backend *gpu, s_gpu_image *source, int32_t sx, int32_t sy, uint32_t w, uint32_t h,
                s_gpu_image *destination, uint32_t level, uint32_t layer, int32_t dx, int32_t dy, uint32_t dw, uint32_t dh)
{
    g_copies++;
    suspend_the_query();
    g_real_ops->cmd_copy_image(gpu, source, sx, sy, w, h, destination, level, layer, dx, dy, dw, dh);
}

#ifndef PROBE_BASELINE
void count_load(s_gpu_backend *gpu, s_gpu_image *const *colors, uint32_t count, s_gpu_image *depth,
                const s_gpu_clear *clear, const s_gpu_color_load *load)
{
    g_in_pass_loads++;
    g_real_ops->cmd_begin_rendering_with_load(gpu, colors, count, depth, clear, load);
}
#endif

void count_operations()
{
    g_real_ops = g_gpu->ops;
    g_counting_ops = *g_real_ops;
    g_counting_ops.cmd_convert_pwl = count_convert;
    g_counting_ops.cmd_copy_image = count_copy;
#ifndef PROBE_BASELINE
    g_counting_ops.cmd_begin_rendering_with_load = count_load;
#endif
    g_gpu->ops = &g_counting_ops;
}

struct Texture {
    s_port_gpu_texture header = {};
    std::vector<uint8_t> memory;
    s_port_gpu_surface seed = {};
};

struct Query {
    int key = 0;
    bool ended = false;
};

struct World {
    std::vector<std::unique_ptr<s_port_gpu_surface>> surfaces;
    std::vector<std::unique_ptr<Texture>> textures;
    std::vector<std::unique_ptr<Query>> queries;
    bool is_querying = false;
};

std::vector<std::unique_ptr<World>> g_worlds_never_reused;

s_port_gpu_surface surface_of(uint32_t format, uint32_t logical_target, uint32_t width, uint32_t height, bool is_depth)
{
    s_port_gpu_surface surface = {};
    surface.width = width;
    surface.height = height;
    surface.d3d_format = format;
    surface.logical_target = logical_target;
    surface.depth = is_depth ? 1u : 0u;
    return surface;
}

s_port_gpu_surface &add_surface(World &world, uint32_t format, uint32_t logical_target, uint32_t size, bool is_depth = false)
{
    world.surfaces.emplace_back(new s_port_gpu_surface(surface_of(format, logical_target, size, size + 8, is_depth)));
    world.surfaces.back()->key = world.surfaces.back().get();
    return *world.surfaces.back();
}

using Random = std::mt19937;
uint32_t pick(Random &random, uint32_t count) { return random() % count; }
bool chance(Random &random, uint32_t percent) { return random() % 100 < percent; }

std::vector<uint8_t> noise(Random &random, size_t bytes, bool is_half_float)
{
    std::vector<uint8_t> texels(bytes);
    for (uint8_t &byte : texels)
        byte = (uint8_t)(random() >> 11);
    if (is_half_float)
        for (size_t i = 1; i < bytes; i += 2)
            if ((texels[i] & 0x7c) == 0x7c)
                texels[i] &= 0xbf;
    return texels;
}

void fill(Random &random, const s_port_gpu_surface &surface)
{
    s_target_entry *target = target_for(&surface);
    const uint32_t texel = metal_format_info(target->host_format).bytes_per_block;
    s_gpu_image_region region = {};
    region.layer_count = region.depth = 1;
    region.width = target->host_width;
    region.height = target->host_height;
    const std::vector<uint8_t> texels = noise(random, (size_t)region.width * region.height * texel,
                                              target->host_format == k_gpu_format_r16g16b16a16_sfloat);
    gpu_image_upload(g_gpu, target->image, &region, 1, texels.data(), (uint32_t)texels.size());
    logical_written(target);
}

void bind(const s_port_gpu_surface *first, const s_port_gpu_surface *second, const s_port_gpu_surface *third,
          const s_port_gpu_surface *depth)
{
    port_gpu_set_render_target(0, first);
    port_gpu_set_render_target(1, second);
    port_gpu_set_render_target(2, third);
    port_gpu_set_depth_stencil(depth);
}

void add_texture(World &world, Random &random, uint32_t format)
{
    world.textures.emplace_back(new Texture{});
    Texture &texture = *world.textures.back();
    texture.memory.resize(16);
    texture.header.key = &texture;
    texture.header.source.base = texture.memory.data();
    texture.header.source.desc.d3d_format = format;
    texture.header.source.desc.dimension = k_xenos_dimension_2d;
    texture.header.source.desc.width = k_size;
    texture.header.source.desc.height = k_size + 8;
    texture.header.source.desc.depth = texture.header.source.desc.levels = 1;
    texture.seed = surface_of(format, 0, k_size, k_size + 8, false);
    texture.seed.key = &texture.seed;
    fill(random, texture.seed);
    bind(&texture.seed, nullptr, nullptr, nullptr);
    port_gpu_resolve(0, 0, nullptr, &texture.header, 0, 0, 0, 0, nullptr, 1.0f, 0);
}

uint32_t new_logical_target()
{
    static uint32_t last = 1000;
    return ++last;
}

World &make_world(Random &random)
{
    g_worlds_never_reused.emplace_back(new World);
    World &world = *g_worlds_never_reused.back();
    const uint32_t codes = k_xenos_format_8_8_8_8, linear = codes | k_gamma;
    const uint32_t shared = new_logical_target(), other = new_logical_target(), wide = new_logical_target();
    add_surface(world, codes, shared, k_size);
    add_surface(world, linear, shared, k_size);
    if (chance(random, 50)) {
        add_surface(world, linear, shared, k_size);
        add_surface(world, codes, shared, k_size);
    } else {
        add_surface(world, k_depth_24_8, shared, k_size, true);
    }
    add_surface(world, codes, other, k_size);
    add_surface(world, linear, other, k_size);
    add_surface(world, k_xenos_format_16_16_16_16_float, wide, k_size);
    add_surface(world, k_xenos_format_16_16_16_16_float, wide, k_size);
    add_surface(world, k_xenos_format_2_10_10_10, new_logical_target(), k_size);
    add_surface(world, codes, new_logical_target(), k_small);
    add_surface(world, linear, new_logical_target(), k_large);
    add_surface(world, k_depth_24_8, new_logical_target(), k_size, true);
    add_surface(world, k_depth_24_8, new_logical_target(), k_large, true);
    add_surface(world, k_depth_24_8, new_logical_target(), k_small, true);
    begin_frame();
    for (const auto &surface : world.surfaces)
        if (!surface->depth)
            fill(random, *surface);
    for (const auto &surface : world.surfaces)
        if (surface->depth) {
            bind(nullptr, nullptr, nullptr, surface.get());
            port_gpu_clear(PORT_GPU_CLEAR_ZBUFFER | PORT_GPU_CLEAR_STENCIL, nullptr, 0.5f, 3, nullptr, 0);
            materialize_target_contents(target_for(surface.get()));
        }
    for (uint32_t i = 0; i < 2; i++) {
        add_texture(world, random, codes);
        add_texture(world, random, linear);
        add_texture(world, random, k_xenos_format_16_16_16_16_float);
    }
    add_texture(world, random, k_xenos_format_2_10_10_10);
    return world;
}

const s_port_gpu_surface *any_surface(World &world, Random &random, bool is_depth)
{
    for (;;) {
        const s_port_gpu_surface *surface = world.surfaces[pick(random, (uint32_t)world.surfaces.size())].get();
        if ((surface->depth != 0) == is_depth)
            return surface;
    }
}

void bind_anything(World &world, Random &random)
{
    const s_port_gpu_surface *first = any_surface(world, random, false);
    const s_port_gpu_surface *second = chance(random, 40) ? any_surface(world, random, false) : nullptr;
    const s_port_gpu_surface *third = chance(random, 15) ? any_surface(world, random, false) : nullptr;
    const s_port_gpu_surface *depth = chance(random, 60) ? any_surface(world, random, true) : nullptr;
    bind(first, second, third, depth);
}

const char k_shaders[] = R"(
#include <metal_stdlib>
using namespace metal;
struct varyings { float4 position [[position]]; };
vertex varyings probe_vs(uint id [[vertex_id]])
{
    const float2 at = float2(id == 1 ? 2.6 : -0.9, id == 2 ? 2.3 : -0.8);
    return { float4(at, id == 0 ? 0.2 : 0.8, 1.0) };
}
struct outputs { float4 c0 [[color(0)]]; float4 c1 [[color(1)]]; float4 c2 [[color(2)]]; };
fragment outputs probe_fs(varyings in [[stage_in]])
{
    const float4 color = fract(in.position.xyxy * float4(0.13, 0.21, 0.37, 0.05)) * 0.9 + 0.05;
    return { color, color.gbar, color.barg };
}
)";

struct PipelineKey {
    uint32_t colors[4], depth, variant, written;
    bool operator<(const PipelineKey &other) const { return memcmp(this, &other, sizeof(*this)) < 0; }
};

id<MTLLibrary> probe_library()
{
    static id<MTLLibrary> library = [metal(g_gpu).device newLibraryWithSource:@(k_shaders) options:nil error:nil];
    return library;
}

id<MTLDepthStencilState> probe_depth_state(uint32_t variant)
{
    MTLDepthStencilDescriptor *descriptor = [MTLDepthStencilDescriptor new];
    descriptor.depthCompareFunction = (variant & 1) ? MTLCompareFunctionLess : MTLCompareFunctionGreaterEqual;
    descriptor.depthWriteEnabled = (variant & 2) != 0;
    if (variant & 4) {
        MTLStencilDescriptor *stencil = [MTLStencilDescriptor new];
        stencil.stencilCompareFunction = MTLCompareFunctionLessEqual;
        stencil.depthStencilPassOperation = MTLStencilOperationIncrementClamp;
        descriptor.frontFaceStencil = descriptor.backFaceStencil = stencil;
    }
    return [metal(g_gpu).device newDepthStencilStateWithDescriptor:descriptor];
}

const s_gpu_pipeline *pipeline_for_the_pass(uint32_t variant, uint32_t written)
{
    static std::map<PipelineKey, std::unique_ptr<MetalPipeline>> pipelines;
    PipelineKey key = {};
    for (uint32_t i = 0; i < 4; i++)
        if (g_pass_color[i] != 0)
            key.colors[i] = (uint32_t)metal_image(g_pass_color[i])->texture.pixelFormat;
    key.depth = g_pass_depth != 0 ? (uint32_t)metal_image(g_pass_depth)->texture.pixelFormat : 0;
    key.variant = variant;
    key.written = written;
    std::unique_ptr<MetalPipeline> &pipeline = pipelines[key];
    if (pipeline == nullptr) {
        pipeline.reset(new MetalPipeline);
        MTLRenderPipelineDescriptor *descriptor = [MTLRenderPipelineDescriptor new];
        descriptor.vertexFunction = [probe_library() newFunctionWithName:@"probe_vs"];
        descriptor.fragmentFunction = [probe_library() newFunctionWithName:@"probe_fs"];
        for (uint32_t i = 0; i < 4; i++) {
            MTLRenderPipelineColorAttachmentDescriptor *color = descriptor.colorAttachments[i];
            color.pixelFormat = (MTLPixelFormat)key.colors[i];
            if (key.colors[i] == 0)
                continue;
            color.blendingEnabled = (variant & 8) != 0;
            color.sourceRGBBlendFactor = MTLBlendFactorBlendColor;
            color.destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
            color.writeMask = !(written & 1u << i) ? MTLColorWriteMaskNone : (variant & 16) ? MTLColorWriteMaskGreen | MTLColorWriteMaskAlpha : MTLColorWriteMaskAll;
        }
        descriptor.depthAttachmentPixelFormat = descriptor.stencilAttachmentPixelFormat = (MTLPixelFormat)key.depth;
        pipeline->xenos = 0;
        pipeline->render = [metal(g_gpu).device newRenderPipelineStateWithDescriptor:descriptor error:nil];
        pipeline->depth_stencil = key.depth != 0 ? probe_depth_state(variant) : probe_depth_state(0);
        if (key.depth == 0)
            pipeline->depth_stencil = [metal(g_gpu).device newDepthStencilStateWithDescriptor:[MTLDepthStencilDescriptor new]];
        pipeline->cull = (variant & 32) ? MTLCullModeFront : MTLCullModeNone;
        pipeline->winding = (variant & 64) ? MTLWindingCounterClockwise : MTLWindingClockwise;
        pipeline->depth_bias = (variant & 2) ? 900.0f : 0.0f;
        pipeline->stencil_front = pipeline->stencil_back = variant % 5;
        for (float &constant : pipeline->blend_constants)
            constant = 0.4f;
    }
    return reinterpret_cast<const s_gpu_pipeline *>(pipeline.get());
}

void draw(Random &random)
{
    const uint32_t variant = pick(random, 128);
    const bool touches = chance(random, 50);
    const uint32_t written = 1u + pick(random, 7);
    const int32_t x = (int32_t)pick(random, 12), y = (int32_t)pick(random, 12);
    const uint32_t width = 4 + pick(random, k_size), height = 4 + pick(random, k_size);
    const bool has_scissor = chance(random, 60), draws = chance(random, 90);
    if (!begin_frame())
        return;
    uint32_t slots = attached_color_slots(written);
    if (!ensure_pass(touches, slots, written, &slots) || !draws)
        return;
    uint32_t pass_width = 0, pass_height = 0;
    gpu_rendering(g_gpu, &pass_width, &pass_height);
    gpu_cmd_set_viewport(g_gpu, (float)x, 0, (float)pass_width, (float)pass_height, 0.1f, 0.9f);
    if (has_scissor)
        gpu_cmd_set_scissor(g_gpu, x, y, width, height);
    else
        gpu_cmd_set_scissor(g_gpu, 0, 0, pass_width, pass_height);
    gpu_cmd_bind_pipeline(g_gpu, pipeline_for_the_pass(variant, written));
    gpu_cmd_draw(g_gpu, 3, 1, 0, 0);
}

struct Area {
    int edges[4];
};

Area any_area(Random &random)
{
    const int left = (int)pick(random, 20), top = (int)pick(random, 20);
    return {{left, top, left + 1 + (int)pick(random, 40), top + 1 + (int)pick(random, 40)}};
}

void clear(Random &random)
{
    const float color[4] = {(float)pick(random, 256) / 255.0f, 0.2f, (float)pick(random, 16) / 15.0f, 0.8f};
    const Area area = any_area(random);
    uint32_t flags = 1u + pick(random, 7);
    if (chance(random, 30))
        flags |= PORT_GPU_CLEAR_ZBUFFER | PORT_GPU_CLEAR_STENCIL;
    if (g_bound_depth == 0)
        flags &= PORT_GPU_CLEAR_TARGETS;
    const bool is_partial = chance(random, 55);
    port_gpu_clear(flags, color, 0.6f, 2, is_partial ? area.edges : nullptr, is_partial ? 1 : 0);
}

void clear_logical_target(Random &random)
{
    const float color[4] = {0.4f, (float)pick(random, 256) / 255.0f, 0.6f, 0.2f};
    port_gpu_clear_logical_targets(1u + pick(random, 3), color, 1.0f, 0, any_area(random).edges);
}

void resolve(World &world, Random &random)
{
    const uint32_t index = pick(random, 2);
    const s_target_entry *source = g_bound_color[index];
    const uint32_t start = pick(random, (uint32_t)world.textures.size());
    const bool is_partial = chance(random, 25), clears = chance(random, 15);
    const Area area = any_area(random);
    if (source == 0 || source->width != k_size)
        return;
    for (uint32_t i = 0; i < world.textures.size(); i++) {
        const Texture &texture = *world.textures[(start + i) % world.textures.size()];
        if (target_host_format(texture.header.source.desc.d3d_format, 0) != source->host_format)
            continue;
        const float color[4] = {0.6f, 1.0f, 0.4f, 0.2f};
        port_gpu_resolve(clears ? k_resolve_clears_color : 0, index, is_partial ? area.edges : nullptr, &texture.header,
                         is_partial ? (uint32_t)area.edges[0] : 0, is_partial ? (uint32_t)area.edges[1] : 0, 0, 0, color,
                         1.0f, 0);
        return;
    }
}

void toggle_query(World &world)
{
    if (world.is_querying) {
        port_gpu_query_end(&world.queries.back()->key);
        world.queries.back()->ended = true;
    } else {
        world.queries.emplace_back(new Query);
        port_gpu_query_begin(&world.queries.back()->key, 0);
    }
    world.is_querying = !world.is_querying;
}

void end_frame(World &world, bool waits)
{
    if (world.is_querying)
        toggle_query(world);
    end_pass();
    if (waits) {
        finish_frame();
    } else if (g_frame_open) {
        submit_frame(0u);
        g_frame_open = 0;
    }
}

void split_the_frame()
{
    if (!begin_frame() || gpu_rendering(g_gpu, 0, 0))
        return;
    static s_gpu_buffer *source, *staging;
    if (source == nullptr) {
        source = gpu_buffer_create(g_gpu, 4096, k_gpu_buffer_storage | k_gpu_buffer_transfer_src, k_gpu_memory_gpu);
        staging = gpu_buffer_create(g_gpu, 4096, k_gpu_buffer_transfer_dst, k_gpu_memory_readback);
    }
    g_gpu->ops->copy_readback_prefix(g_gpu, source, staging, 4096);
}

const char *kind_name(uint32_t kind)
{
    return kind < 25 ? "bind" : kind < 55 ? "draw" : kind < 67 ? "clear" : kind < 71 ? "clear logical" : kind < 87 ? "resolve"
           : kind < 91 ? "query" : kind < 93 ? "end pass" : kind < 96 ? "split" : "end frame";
}

int index_of(const World &world, const s_target_entry *target)
{
    for (size_t i = 0; i < world.surfaces.size(); i++)
        if (target != 0 && target->key == world.surfaces[i].get())
            return (int)i;
    return -1;
}

void describe(const World &world, uint32_t index, uint32_t kind)
{
    if (!g_print_log)
        return;
    fprintf(stderr, "step %u %s | rt0 %d rt1 %d rt2 %d depth %d | rendering %d loads %u conversions %u copies %u |", index,
            kind_name(kind), index_of(world, g_bound_color[0]), index_of(world, g_bound_color[1]),
            index_of(world, g_bound_color[2]), index_of(world, g_bound_depth), gpu_rendering(g_gpu, 0, 0),
            g_in_pass_loads, g_conversions, g_copies);
    for (uint32_t i = 0; i < 3; i++)
        if (g_pass_color[i] != 0)
            for (uint32_t j = 0; j < g_targets.count; j++)
                if (g_targets.items[j].image == g_pass_color[i])
                    fprintf(stderr, " pass%u=%d", i, index_of(world, &g_targets.items[j]));
    fprintf(stderr, " depth=%d size %ux%u\n", g_pass_depth != 0, metal(g_gpu).rendering_width, metal(g_gpu).rendering_height);
}

bool is_kept(uint32_t index)
{
    const char *kept = getenv("PROBE_KEEP");
    return kept == nullptr || std::string(kept).find("," + std::to_string(index) + ",") != std::string::npos;
}

void step(World &world, uint32_t seed, uint32_t index)
{
    Random random(seed * 1009u + index);
    const uint32_t kind = pick(random, 100);
    if (!is_kept(index))
        return;
    const struct AtTheEnd {
        const World &world;
        uint32_t index, kind;
        ~AtTheEnd() { describe(world, index, kind); }
    } description{world, index, kind};
    if (kind < 25)
        bind_anything(world, random);
    else if (kind < 55)
        draw(random);
    else if (kind < 67)
        clear(random);
    else if (kind < 71)
        clear_logical_target(random);
    else if (kind < 87)
        resolve(world, random);
    else if (kind < 91 && begin_frame())
        toggle_query(world);
    else if (kind < 93)
        end_pass();
    else if (kind < 96)
        split_the_frame();
    else
        end_frame(world, kind == 99);
}

void finish_frame_and_wait()
{
    finish_frame();
    const MetalBackend &backend = metal(g_gpu);
    for (uint32_t waited = 0; waited < 20000 && backend.completed_serial.load() < backend.frame_serial; waited++)
        [NSThread sleepForTimeInterval:0.0002];
}

std::vector<uint8_t> pixels_of(s_gpu_image *image)
{
    begin_frame();
    end_pass();
    s_gpu_image_desc desc = {};
    gpu_image_get_desc(g_gpu, image, &desc);
    const uint32_t texel = desc.format == gpu_caps(g_gpu)->depth_stencil_format ? 4u : metal_format_info(desc.format).bytes_per_block;
    const uint32_t bytes = desc.width * desc.height * texel;
    s_gpu_buffer *buffer = gpu_buffer_create(g_gpu, bytes, k_gpu_buffer_transfer_dst, k_gpu_memory_readback);
    gpu_cmd_copy_image_to_buffer(g_gpu, image, 0, 0, 0, 0, desc.width, desc.height, buffer, 0);
    finish_frame_and_wait();
    const uint8_t *pixels = (const uint8_t *)gpu_buffer_mapped(g_gpu, buffer);
    const std::vector<uint8_t> copy(pixels, pixels + bytes);
    gpu_buffer_destroy(g_gpu, buffer);
    return copy;
}

void print_pixels(uint32_t seed, const char *what, size_t index, s_gpu_image *image)
{
    const std::vector<uint8_t> pixels = pixels_of(image);
    if (const char *folder = getenv("PROBE_DUMP")) {
        s_gpu_image_desc desc = {};
        gpu_image_get_desc(g_gpu, image, &desc);
        const std::string path = std::string(folder) + "/" + what + std::to_string(index) + "." + std::to_string(desc.width);
        FILE *file = fopen(path.c_str(), "wb");
        fwrite(pixels.data(), 1, pixels.size(), file);
        fclose(file);
    }
    printf("seed %u %s %zu %08x\n", seed, what, index, gpu_hash_bytes(2166136261u, pixels.data(), (uint32_t)pixels.size()));
}

void print_outcome(uint32_t seed, World &world)
{
    for (size_t i = 0; i < world.queries.size(); i++) {
        uint32_t samples = 0;
        const int is_ready = port_gpu_query_result(&world.queries[i]->key, &samples);
        printf("seed %u query %zu %d %u\n", seed, i, is_ready, samples);
    }
    for (size_t i = 0; i < world.textures.size(); i++) {
        s_texture_entry *entry = texture_entry(world.textures[i]->header.key, false);
        begin_frame();
        materialize_pending_7e3(entry);
        print_pixels(seed, "texture", i, entry->image);
    }
    for (size_t i = 0; i < world.surfaces.size(); i++) {
        const s_port_gpu_surface *surface = world.surfaces[i].get();
        begin_frame();
        surface->depth ? bind(nullptr, nullptr, nullptr, surface) : bind(surface, nullptr, nullptr, nullptr);
        ensure_pass(surface->depth != 0, attached_color_slots(1));
        end_pass();
        s_target_entry *target = target_for(surface);
        printf("seed %u links %zu %d %u\n", seed, i, target->snapshot_texture != 0, target->pending_clear_flags);
        print_pixels(seed, "surface", i, target_read_image(target));
    }
}

void run_seed(uint32_t seed)
{
    Random random(seed);
    World &world = make_world(random);
    for (uint32_t i = 0; i < k_steps; i++)
        step(world, seed, i);
    end_frame(world, false);
    begin_frame();
    finish_frame_and_wait();
    print_outcome(seed, world);
    bind(nullptr, nullptr, nullptr, nullptr);
}

void print_backend_log(void *, const char *text) { fputs(text, stderr); }

bool start_device(bool is_version_3)
{
    s_gpu_backend_create_info info = {};
    info.device_index = -1;
    info.log = print_backend_log;
    info.shader_abi = SHADER_PACK_VERSION;
    if (metal_gpu_backend_create(&info, &g_gpu) != k_gpu_ok)
        return false;
    g_started = 1;
    g_xenos = is_version_3;
    count_operations();
    return true;
}

}

#ifndef PROBE_NO_MAIN
int main(int argc, char **argv)
{
    using namespace color_load_fuzz;
    const uint32_t first = argc > 1 ? (uint32_t)atoi(argv[1]) : 1, last = argc > 2 ? (uint32_t)atoi(argv[2]) : 50;
    const bool is_version_3 = argc > 3 && atoi(argv[3]) != 0;
    g_res_scale = argc > 4 ? (uint32_t)atoi(argv[4]) : 1;
    g_print_log = getenv("PROBE_LOG") != nullptr;
    @autoreleasepool {
        if (!start_device(is_version_3))
            return 1;
        for (uint32_t seed = first; seed <= last; seed++)
            @autoreleasepool {
                run_seed(seed);
            }
        gpu_wait_idle(g_gpu);
    }
    fprintf(stderr, "in-pass loads %u, conversions %u, copies %u\n", g_in_pass_loads, g_conversions, g_copies);
    return 0;
}
#endif
