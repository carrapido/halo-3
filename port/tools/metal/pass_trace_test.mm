#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <objc/runtime.h>

#include <algorithm>
#include <atomic>
#include <math.h>
#include <mutex>
#include <stdio.h>
#include <string>
#include <vector>
#include <zlib.h>

#include "../../sdk/d3d/metal_bind.h"
#include "../../shaders/shader_pack.h"

struct PackStream {
    const uint8_t *next_in;
    uint32_t avail_in, total_in;
    uint8_t *next_out;
    uint32_t avail_out, total_out;
};

extern "C" {
int PORT_MS_ABI z_inflateInit2_(PackStream *, int, const char *, int) { return Z_STREAM_ERROR; }
int PORT_MS_ABI z_inflate(PackStream *, int) { return Z_STREAM_ERROR; }
int PORT_MS_ABI z_inflateEnd(PackStream *) { return Z_OK; }
int port_window_is_focused(void) { return 1; }
}

@interface OffscreenDrawable : NSObject
@property(nonatomic, strong) id<MTLTexture> texture;
@end
@implementation OffscreenDrawable
@end

namespace pass_trace_test {

constexpr uint32_t k_width = 1600, k_height = 1000;
constexpr uint32_t k_large_triangles = 10, k_large_draws = 2;
constexpr uint32_t k_vertex_heavy_vertices = 30000;
constexpr uint32_t k_prefix_bytes = 256;
constexpr uint32_t k_default_period = 120;

const char k_shaders[] = R"(
#include <metal_stdlib>
using namespace metal;
struct Corner { float4 position [[position]]; };
float busy(float x, uint loops)
{
    for (uint i = 0; i < loops; i++)
        x = sin(x) + 1.0;
    return x;
}
vertex Corner large_triangle(uint id [[vertex_id]])
{
    return { float4(id % 3 == 1 ? 3.0 : -1.0, id % 3 == 2 ? 3.0 : -1.0, 0.5, 1.0) };
}
vertex Corner slow_tiny_triangle(uint id [[vertex_id]])
{
    return { float4(float2(id % 3 == 1, id % 3 == 2) * 1e-6 + busy(id, 400) * 1e-9, 0.5, 1.0) };
}
fragment float4 slow_pixel(Corner in [[stage_in]]) { return float4(busy(in.position.x, 20) * 0.1); }
kernel void any_kernel(uint id [[thread_position_in_grid]]) {}
)";

uint32_t g_checks, g_failures;
s_gpu_backend *g_gpu;
std::mutex g_log_lock;
std::vector<std::string> g_log;
std::atomic<uint32_t> g_counter_buffers{0};

enum class GpuClock { real, stopped, backwards };
std::atomic<GpuClock> g_gpu_clock{GpuClock::real};
std::atomic<MTLTimestamp> g_faked_gpu_time{1000000000};

bool expect(bool holds, const std::string &what)
{
    g_checks++;
    g_failures += holds ? 0u : 1u;
    printf("%s %s\n", holds ? "ok  " : "FAIL", what.c_str());
    return holds;
}

void keep_log(void *, const char *text)
{
    std::lock_guard<std::mutex> guard(g_log_lock);
    g_log.push_back(text);
    printf("%s", text);
}

std::vector<std::string> trace_lines()
{
    std::lock_guard<std::mutex> guard(g_log_lock);
    std::vector<std::string> lines;
    for (const std::string &line : g_log)
        if (line.compare(0, 6, "gpass:") == 0)
            lines.push_back(line);
    return lines;
}

void forget_log()
{
    std::lock_guard<std::mutex> guard(g_log_lock);
    g_log.clear();
}

void count_counter_buffers(id<MTLDevice> device)
{
    using Make = id<MTLCounterSampleBuffer> (*)(id, SEL, MTLCounterSampleBufferDescriptor *, NSError **);
    const SEL selector = @selector(newCounterSampleBufferWithDescriptor:error:);
    Method method = class_getInstanceMethod(object_getClass(device), selector);
    const Make make = (Make)method_getImplementation(method);
    method_setImplementation(method, imp_implementationWithBlock(
        ^id<MTLCounterSampleBuffer>(id self, MTLCounterSampleBufferDescriptor *descriptor, NSError **error) {
            g_counter_buffers++;
            return make(self, selector, descriptor, error);
        }));
}

void replace_gpu_clock(id<MTLDevice> device)
{
    using Sample = void (*)(id, SEL, MTLTimestamp *, MTLTimestamp *);
    const SEL selector = @selector(sampleTimestamps:gpuTimestamp:);
    Method method = class_getInstanceMethod(object_getClass(device), selector);
    const Sample sample = (Sample)method_getImplementation(method);
    method_setImplementation(method, imp_implementationWithBlock(^(id self, MTLTimestamp *cpu, MTLTimestamp *gpu) {
        sample(self, selector, cpu, gpu);
        if (g_gpu_clock != GpuClock::real)
            *gpu = g_faked_gpu_time.fetch_sub(g_gpu_clock == GpuClock::backwards ? 1000 : 0);
    }));
}

struct Scene {
    s_gpu_image *color, *depth, *copy, *half_size, *uploaded, *gamma_codes, *linear;
    s_gpu_render_target *presented;
    OffscreenDrawable *drawable;
    s_gpu_buffer *source, *staging;
    MetalPipeline large, vertex_heavy, kernel;
};

s_gpu_image *make_image(uint32_t format, uint32_t width, uint32_t height, uint32_t usage)
{
    s_gpu_image_desc desc = {};
    desc.view_type = k_gpu_view_2d;
    desc.format = format;
    desc.width = width;
    desc.height = height;
    desc.depth = desc.mip_levels = desc.array_layers = 1;
    desc.usage = usage;
    return gpu_image_create(g_gpu, &desc);
}

id<MTLRenderPipelineState> make_render_state(id<MTLLibrary> library, NSString *vertex)
{
    MTLRenderPipelineDescriptor *descriptor = [MTLRenderPipelineDescriptor new];
    descriptor.vertexFunction = [library newFunctionWithName:vertex];
    descriptor.fragmentFunction = [library newFunctionWithName:@"slow_pixel"];
    descriptor.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    descriptor.colorAttachments[0].blendingEnabled = YES;
    descriptor.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOne;
    return [metal(g_gpu).device newRenderPipelineStateWithDescriptor:descriptor error:nil];
}

OffscreenDrawable *make_drawable()
{
    MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                          width:k_width
                                                                                         height:k_height
                                                                                      mipmapped:NO];
    descriptor.usage = MTLTextureUsageRenderTarget;
    descriptor.storageMode = MTLStorageModePrivate;
    OffscreenDrawable *drawable = [OffscreenDrawable new];
    drawable.texture = [metal(g_gpu).device newTextureWithDescriptor:descriptor];
    return drawable;
}

Scene make_scene()
{
    const uint32_t color_usage = k_gpu_image_color_attachment | k_gpu_image_sampled | k_gpu_image_transfer_src |
                                 k_gpu_image_transfer_dst;
    Scene scene = {};
    scene.color = make_image(k_gpu_format_r8g8b8a8_unorm, k_width, k_height, color_usage);
    scene.copy = make_image(k_gpu_format_r8g8b8a8_unorm, k_width, k_height, color_usage);
    scene.half_size = make_image(k_gpu_format_r8g8b8a8_unorm, k_width / 2, k_height / 2, color_usage);
    scene.uploaded = make_image(k_gpu_format_r8g8b8a8_unorm, 64, 64, k_gpu_image_sampled | k_gpu_image_transfer_dst);
    scene.depth = make_image(gpu_caps(g_gpu)->depth_stencil_format, k_width, k_height,
                             k_gpu_image_depth_stencil_attachment);
    const uint32_t converted_usage = k_gpu_image_sampled | k_gpu_image_storage;
    scene.gamma_codes = make_image(k_gpu_format_r8g8b8a8_unorm, k_width, k_height, converted_usage);
    scene.linear = make_image(k_gpu_format_r16g16b16a16_unorm, k_width, k_height, converted_usage);
    scene.presented = gpu_render_target_create(g_gpu, k_width, k_height, k_gpu_format_r8g8b8a8_unorm, 0);
    scene.drawable = make_drawable();
    const uint32_t buffer_usage = k_gpu_buffer_storage | k_gpu_buffer_transfer_src | k_gpu_buffer_transfer_dst;
    scene.source = gpu_buffer_create(g_gpu, k_prefix_bytes, buffer_usage, k_gpu_memory_gpu);
    scene.staging = gpu_buffer_create(g_gpu, k_prefix_bytes, buffer_usage, k_gpu_memory_readback);

    id<MTLDevice> device = metal(g_gpu).device;
    id<MTLLibrary> library = [device newLibraryWithSource:@(k_shaders) options:nil error:nil];
    scene.large.render = make_render_state(library, @"large_triangle");
    scene.large.hashes[1] = 0xfeedull;
    scene.vertex_heavy.render = make_render_state(library, @"slow_tiny_triangle");
    scene.kernel.bind_point = k_gpu_bind_compute;
    scene.kernel.compute = [device newComputePipelineStateWithFunction:[library newFunctionWithName:@"any_kernel"]
                                                                 error:nil];
    expect(scene.large.render != nil && scene.vertex_heavy.render != nil && scene.kernel.compute != nil,
           "the synthetic pipelines are made");
    return scene;
}

void upload(const Scene &scene)
{
    static const std::vector<uint8_t> texels(64 * 64 * 4, 7);
    s_gpu_image_region region = {};
    region.layer_count = region.depth = 1;
    region.width = region.height = 64;
    gpu_image_upload(g_gpu, scene.uploaded, &region, 1, texels.data(), (uint32_t)texels.size());
}

void clearing_pass_without_draws(const Scene &scene)
{
    s_gpu_clear clear = {};
    clear.flags = k_gpu_clear_color | k_gpu_clear_depth | k_gpu_clear_stencil;
    clear.color_mask = 1;
    s_gpu_image *color = scene.color;
    gpu_cmd_begin_rendering(g_gpu, &color, 1, scene.depth, &clear);
    gpu_cmd_end_rendering(g_gpu);
}

void drawing_pass(s_gpu_image *color, const MetalPipeline &pipeline, uint32_t draws, uint32_t vertices)
{
    gpu_cmd_begin_rendering(g_gpu, &color, 1, nullptr, nullptr);
    gpu_cmd_bind_pipeline(g_gpu, reinterpret_cast<const s_gpu_pipeline *>(&pipeline));
    for (uint32_t i = 0; i < draws; i++)
        gpu_cmd_draw(g_gpu, vertices, 1, 0, 0);
    gpu_cmd_end_rendering(g_gpu);
}

void large_triangles_pass(const Scene &scene)
{
    drawing_pass(scene.color, scene.large, k_large_draws, 3 * k_large_triangles);
}

void dispatch(const Scene &scene)
{
    gpu_cmd_bind_pipeline(g_gpu, reinterpret_cast<const s_gpu_pipeline *>(&scene.kernel));
    gpu_cmd_dispatch(g_gpu, 1000, 1, 1);
}

void record_every_kind_of_pass(const Scene &scene)
{
    clearing_pass_without_draws(scene);
    large_triangles_pass(scene);
    dispatch(scene);
    gpu_cmd_copy_image(g_gpu, scene.color, 0, 0, k_width, k_height, scene.copy, 0, 0, 0, 0, k_width, k_height);
    gpu_cmd_copy_image(g_gpu, scene.color, 0, 0, k_width, k_height, scene.half_size, 0, 0, 0, 0, k_width / 2,
                       k_height / 2);
    upload(scene);
}

const std::vector<std::string> k_every_kind_in_order = {"uploads",     "render_pass", "render_pass",
                                                        "compute",     "copy",        "copy_draw"};

struct PassLine {
    uint32_t index;
    std::string kind, text;
    float ms;
};

struct TraceTotal {
    float total_ms, gpu_ms, difference_ms, overlap_ms;
};

struct TracedFrame {
    uint32_t serial, passes, omitted, unsampled;
    std::vector<PassLine> lines;
    std::vector<TraceTotal> totals;
};

bool parse_pass(const std::string &line, PassLine &pass)
{
    char kind[32];
    if (sscanf(line.c_str(), "gpass: #%u %31s", &pass.index, kind) != 2)
        return false;
    pass.kind = kind;
    pass.text = line;
    const size_t time = line.rfind("| ");
    return time != std::string::npos && sscanf(line.c_str() + time, "| %f ms", &pass.ms) == 1;
}

std::vector<TracedFrame> parse_trace(const std::vector<std::string> &lines)
{
    std::vector<TracedFrame> frames;
    for (const std::string &line : lines) {
        TracedFrame frame = {};
        TraceTotal total = {};
        PassLine pass = {};
        if (sscanf(line.c_str(), "gpass: frame %u passes=%u omitted=%u unsampled=%u", &frame.serial, &frame.passes,
                   &frame.omitted, &frame.unsampled) == 4)
            frames.push_back(frame);
        else if (!frames.empty() && parse_pass(line, pass))
            frames.back().lines.push_back(pass);
        else if (!frames.empty() &&
                 sscanf(line.c_str(), "gpass: frame %u total=%f ms gpu=%f ms difference=%f ms overlap=%f ms",
                        &frame.serial, &total.total_ms, &total.gpu_ms, &total.difference_ms, &total.overlap_ms) == 5)
            frames.back().totals.push_back(total);
    }
    return frames;
}

void run_frame(const Scene &scene, void (*record)(const Scene &))
{
    gpu_frame_begin(g_gpu);
    record(scene);
    gpu_frame_end(g_gpu, 1);
}

void wait_for_completion_handlers()
{
    const MetalBackend &backend = metal(g_gpu);
    for (uint32_t waited = 0; waited < 5000 && backend.completed_serial.load() < backend.frame_serial; waited++)
        [NSThread sleepForTimeInterval:0.001];
}

std::vector<TracedFrame> trace_of_frames(const Scene &scene, uint32_t frames, void (*record)(const Scene &))
{
    forget_log();
    for (uint32_t i = 0; i < frames; i++)
        run_frame(scene, record);
    wait_for_completion_handlers();
    return parse_trace(trace_lines());
}

std::vector<std::string> kinds_of(const TracedFrame &frame)
{
    std::vector<std::string> kinds;
    for (const PassLine &line : frame.lines)
        kinds.push_back(line.kind);
    return kinds;
}

bool are_numbered_in_order(const std::vector<PassLine> &lines)
{
    for (size_t i = 0; i < lines.size(); i++)
        if (lines[i].index != i)
            return false;
    return true;
}

bool says(const PassLine &line, const std::vector<std::string> &words)
{
    return std::all_of(words.begin(), words.end(),
                       [&](const std::string &word) { return line.text.find(word) != std::string::npos; });
}

float sum_of(const std::vector<PassLine> &lines)
{
    float ms = 0.0f;
    for (const PassLine &line : lines)
        ms += line.ms;
    return ms;
}

float gpu_ms_reported()
{
    s_metal_frame_timings timings = {};
    metal_gpu_frame_timings(g_gpu, &timings);
    return timings.gpu_frame_ms;
}

void expect_total_consistent(const TracedFrame &frame, const std::string &name)
{
    if (!expect(frame.totals.size() == 1, name + " ends with one total"))
        return;
    const TraceTotal &total = frame.totals[0];
    expect(fabsf(total.gpu_ms - gpu_ms_reported()) < 0.01f, name + "'s gpu is the gpu_ms the backend reports");
    expect(fabsf(total.total_ms + total.difference_ms - total.gpu_ms) < 0.01f, name + "'s difference is gpu - total");
    expect(fabsf(sum_of(frame.lines) - total.total_ms) < 0.05f, name + "'s passes add up to the total");
    expect(total.total_ms <= total.gpu_ms + 0.1f, name + "'s passes take no longer than the frame");
    expect(total.total_ms >= total.gpu_ms * 0.8f, name + "'s passes explain at least 80 % of the frame");
}

void test_the_period_is_logged(uint32_t period)
{
    std::lock_guard<std::mutex> guard(g_log_lock);
    std::vector<std::string> lines;
    for (const std::string &line : g_log)
        if (line.find("HALO3_METAL_PASS_TRACE") != std::string::npos)
            lines.push_back(line);
    if (period == 0) {
        expect(lines.empty(), "switched off: nothing is said about a period");
        return;
    }
    const std::string said = "metal: HALO3_METAL_PASS_TRACE: one frame in " + std::to_string(period) + " is traced";
    expect(lines.size() == 1 && lines[0].find(said) == 0, "the log says once: " + said);
}

void test_the_default_period_traces_one_frame(const Scene &scene)
{
    const std::vector<TracedFrame> frames = trace_of_frames(scene, k_default_period, clearing_pass_without_draws);
    expect(frames.size() == 1, "HALO3_METAL_PASS_TRACE=1 traces one frame in " + std::to_string(k_default_period));
}

void test_one_frame_a_period_lists_its_passes(const Scene &scene, uint32_t period)
{
    const uint32_t buffers_before = g_counter_buffers;
    const std::vector<TracedFrame> frames = trace_of_frames(scene, 2 * period, record_every_kind_of_pass);
    if (!expect(frames.size() == 2, "two periods of frames trace two frames"))
        return;
    expect(frames[1].serial - frames[0].serial == period, "the traced frames are one period apart");
    expect(g_counter_buffers - buffers_before == 2, "only the traced frames make a counter buffer");
    const TracedFrame &frame = frames[1];
    if (!expect(kinds_of(frame) == k_every_kind_in_order, "one line per pass, in frame order, uploads first"))
        return;
    expect(frame.passes == frame.lines.size() && frame.omitted == 0 && frame.unsampled == 0,
           "the frame's first line counts its passes, none omitted or unsampled");
    expect(are_numbered_in_order(frame.lines), "the passes are numbered in order");
    const PassLine &empty = frame.lines[1], &large = frame.lines[2];
    expect(says(empty, {"1600x1000", "r8g8b8a8_unorm[clear/store]", "d32_sfloat_s8_uint[clear/store]", "x1", "draws=0"}),
           "the pass without draws names its attachments, their actions and its sample count");
    expect(says(large, {"1600x1000", "r8g8b8a8_unorm[load/store]", "draws=2", "ps=000000000000feed", "vertex=",
                        "fragment="}),
           "the pass with draws names its attachment, its draws, its pixel shader and both stages");
    expect(says(frame.lines[3], {"dispatches=1"}), "the compute pass counts its dispatches");
    expect(says(frame.lines[4], {"1600x1000", "r8g8b8a8_unorm", "copies=1"}), "the copy names its destination");
    expect(says(frame.lines[5], {"800x500", "draws=1"}), "the scaling copy names its destination");
    expect(large.ms > 1.0f && large.ms > 4.0f * empty.ms, "many large triangles take longer than an empty pass");
    expect_total_consistent(frame, "the frame");
}

void decode_gamma(const Scene &scene) { gpu_cmd_convert_pwl(g_gpu, scene.gamma_codes, scene.linear, 0); }
void encode_gamma(const Scene &scene) { gpu_cmd_convert_pwl(g_gpu, scene.linear, scene.gamma_codes, 1); }

void present(const Scene &scene)
{
    MetalBackend &backend = metal(g_gpu);
    backend.drawable = (id<CAMetalDrawable>)scene.drawable;
    gpu_cmd_blit_to_swapchain(g_gpu, scene.presented);
    backend.drawable = nil;
}

void record_helpers_and_present(const Scene &scene)
{
    decode_gamma(scene);
    large_triangles_pass(scene);
    encode_gamma(scene);
    decode_gamma(scene);
    present(scene);
}

void test_helper_kernels_and_the_present_are_named(const Scene &scene, uint32_t period)
{
    const std::vector<TracedFrame> frames = trace_of_frames(scene, period, record_helpers_and_present);
    const std::vector<std::string> kinds = {"compute", "render_pass", "compute", "present"};
    if (!expect(frames.size() == 1 && kinds_of(frames[0]) == kinds,
                "helper kernels back to back share a pass, and the present has its own"))
        return;
    const std::string decode = " h3_pwl_decode 1600x1000 r8g8b8a8_unorm to r16g16b16a16_unorm";
    const std::string encode = " h3_pwl_encode 1600x1000 r16g16b16a16_unorm to r8g8b8a8_unorm";
    const TracedFrame &frame = frames[0];
    expect(says(frame.lines[0], {"compute" + decode + " |", "dispatches=1"}),
           "a helper kernel's pass names it, its size and its formats");
    expect(says(frame.lines[2], {"compute" + encode + decode + " |", "dispatches=2"}),
           "two helper kernels that share a pass are both named, in order");
    expect(says(frame.lines[3], {"present 1600x1000 b8g8r8a8_unorm[clear/store]", "draws=1", "vertex=", "fragment="}),
           "the present names its attachment and its draw, and both its stages are timed");
    expect(frame.unsampled == 0, "the helper kernels and the present are timed");
}

void record_every_kind_with_helpers(const Scene &scene)
{
    record_every_kind_of_pass(scene);
    record_helpers_and_present(scene);
}

void test_switched_off_leaves_nothing(const Scene &scene)
{
    trace_of_frames(scene, 8, record_every_kind_with_helpers);
    expect(trace_lines().empty(), "switched off: no trace line");
    expect(g_counter_buffers == 0, "switched off: no counter buffer is made");
}

bool has_no_times(const TracedFrame &frame)
{
    return std::all_of(frame.lines.begin(), frame.lines.end(), [](const PassLine &line) {
        const bool is_render = line.kind == "render_pass" || line.kind == "copy_draw";
        const bool is_compute = line.kind == "compute";
        return line.ms == 0.0f && says(line, is_render    ? std::vector<std::string>{"vertex=?", "fragment=?"}
                                             : is_compute ? std::vector<std::string>{"compute=?"}
                                                          : std::vector<std::string>{"blit=?"});
    });
}

void test_no_times_without_a_running_gpu_clock(const Scene &scene, uint32_t period, GpuClock clock,
                                               const std::string &name)
{
    g_gpu_clock = clock;
    const std::vector<TracedFrame> frames = trace_of_frames(scene, period, record_every_kind_of_pass);
    g_gpu_clock = GpuClock::real;
    if (!expect(frames.size() == 1 && kinds_of(frames[0]) == k_every_kind_in_order, name + ": the passes are listed"))
        return;
    const TracedFrame &frame = frames[0];
    expect(frame.unsampled == frame.passes, name + ": every pass is counted as unsampled");
    expect(has_no_times(frame), name + ": no stage has a time and no pass a share");
    expect(frame.totals.size() == 1 && frame.totals[0].total_ms == 0.0f && frame.totals[0].overlap_ms == 0.0f &&
               frame.totals[0].gpu_ms > 0.0f,
           name + ": the total is zero and the frame's own time is kept");
}

void record_split(const Scene &scene)
{
    large_triangles_pass(scene);
    expect(gpu_copy_readback_prefix(g_gpu, scene.source, scene.staging, k_prefix_bytes) == 1, "the frame is split");
    drawing_pass(scene.copy, scene.vertex_heavy, 1, k_vertex_heavy_vertices);
}

float covered_ms(id<MTLCommandBuffer> first, id<MTLCommandBuffer> second)
{
    const double overlap = std::min(first.GPUEndTime, second.GPUEndTime) - std::max(first.GPUStartTime, second.GPUStartTime);
    const double sum = first.GPUEndTime - first.GPUStartTime + second.GPUEndTime - second.GPUStartTime;
    printf("split frame: first part 0.000 .. %.3f ms, second part %.3f .. %.3f ms\n",
           (first.GPUEndTime - first.GPUStartTime) * 1e3, (second.GPUStartTime - first.GPUStartTime) * 1e3,
           (second.GPUEndTime - first.GPUStartTime) * 1e3);
    return (float)((sum - std::max(overlap, 0.0)) * 1e3);
}

void test_split_frame_counts_no_moment_twice(const Scene &scene)
{
    run_frame(scene, record_split);
    wait_for_completion_handlers();
    const MetalFrame &frame = metal(g_gpu).frames[gpu_frame_index(g_gpu)];
    const float covered = covered_ms(frame.readback_prefix, frame.submitted), reported = gpu_ms_reported();
    printf("split frame: %.3f ms covered by its parts, %.3f ms reported\n", covered, reported);
    expect(fabsf(covered - reported) < 0.01f, "gpu_ms of a split frame is the time its parts cover");
}

size_t command_buffers_listed(const std::vector<std::string> &lines)
{
    return (size_t)std::count_if(lines.begin(), lines.end(),
                                 [](const std::string &line) { return line.find(" part ") != std::string::npos; });
}

void test_split_frame_is_traced_whole(const Scene &scene, uint32_t period)
{
    const std::vector<TracedFrame> frames = trace_of_frames(scene, period, record_split);
    if (!expect(frames.size() == 1, "a period of split frames traces one frame"))
        return;
    expect(kinds_of(frames[0]) == std::vector<std::string>({"render_pass", "copy", "render_pass"}),
           "a split frame lists the passes of both parts in order");
    expect(command_buffers_listed(trace_lines()) == 2, "a split frame lists when each of its command buffers ran");
}

bool start_backend()
{
    s_gpu_backend_create_info info = {};
    info.device_index = -1;
    info.log = keep_log;
    info.shader_abi = SHADER_PACK_VERSION;
    return expect(metal_gpu_backend_create(&info, &g_gpu) == k_gpu_ok, "the Metal backend is made");
}

void test_all(uint32_t period)
{
    test_the_period_is_logged(period == 1 ? k_default_period : period);
    const Scene scene = make_scene();
    if (period == 0) {
        test_switched_off_leaves_nothing(scene);
    } else if (period == 1) {
        test_the_default_period_traces_one_frame(scene);
    } else {
        test_one_frame_a_period_lists_its_passes(scene, period);
        test_split_frame_is_traced_whole(scene, period);
        test_helper_kernels_and_the_present_are_named(scene, period);
        test_no_times_without_a_running_gpu_clock(scene, period, GpuClock::stopped, "a stopped GPU clock");
        test_no_times_without_a_running_gpu_clock(scene, period, GpuClock::backwards, "a GPU clock that went back");
    }
    test_split_frame_counts_no_moment_twice(scene);
    gpu_wait_idle(g_gpu);
}

}

int main()
{
    using namespace pass_trace_test;
    setvbuf(stdout, nullptr, _IOLBF, 0);
    const uint32_t period = (uint32_t)atoi(getenv("HALO3_METAL_PASS_TRACE"));
    printf("period %u\n", period);
    @autoreleasepool {
        count_counter_buffers(MTLCreateSystemDefaultDevice());
        replace_gpu_clock(MTLCreateSystemDefaultDevice());
        if (start_backend())
            test_all(period);
    }
    printf("%u checks, %u failures\n", g_checks, g_failures);
    return g_failures == 0 ? 0 : 1;
}
