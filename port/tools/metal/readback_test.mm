#include "../../sdk/d3d/gpu_device.cpp"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <atomic>
#include <chrono>
#include <memory>
#include <mutex>
#include <stdio.h>
#include <string>
#include <thread>
#include <time.h>
#include <vector>

#include "../../sdk/d3d/metal_bind.h"
#include "../../sdk/d3d/metal_internal.h"

static std::vector<std::string> g_log;
static std::mutex g_log_lock;

static void keep_log_line(const char *text)
{
    std::lock_guard<std::mutex> guard(g_log_lock);
    g_log.push_back(text);
    fputs(text, stdout);
}

extern "C" {
int port_window_is_focused(void) { return 1; }
void port_write_error(const char *text) { keep_log_line(text); }
unsigned long port_config_revision(void) { return 0; }
unsigned int PORT_MS_ABI port_config_anisotropy(void) { return 0; }
uint32_t PORT_MS_ABI GetCurrentThreadId(void) { return 1; }
unsigned int PORT_MS_ABI port_tag_address_of(const void *pointer) { return (unsigned int)(uintptr_t)pointer; }
int PORT_MS_ABI QueryPerformanceCounter(long long *count)
{
    *count = (long long)clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    return 1;
}
int PORT_MS_ABI QueryPerformanceFrequency(long long *frequency)
{
    *frequency = 1000000000ll;
    return 1;
}
}

namespace readback_test {

constexpr char k_snapshot_switch[] = "HALO3_METAL_READBACK_SNAPSHOT";
constexpr uint32_t k_ripple_buffer_bytes = 128u * 128u;
constexpr uint32_t k_heavy_buffer_bytes = 64u << 20;
constexpr uint32_t k_heavy_copies = 24;
constexpr uint32_t k_gate_watchdog_ms = 1500;
constexpr uint32_t k_frames_between_statistics = 120;

uint32_t g_checks, g_failures;
bool g_snapshots_on;
uint32_t g_locks_from_snapshot, g_locks_stopping_frame;
uint32_t g_frames_ended;

bool expect(bool holds, const std::string &what)
{
    g_checks++;
    g_failures += holds ? 0u : 1u;
    printf("%s %s\n", holds ? "ok  " : "FAIL", what.c_str());
    return holds;
}

struct ExportedMemory {
    std::vector<uint8_t> memory;
    uint32_t endian;
};

std::vector<std::unique_ptr<ExportedMemory>> g_memory_never_reused;

ExportedMemory &exported_memory(uint32_t endian)
{
    g_memory_never_reused.emplace_back(new ExportedMemory{std::vector<uint8_t>(k_ripple_buffer_bytes, 0xeeu), endian});
    return *g_memory_never_reused.back();
}

std::vector<uint8_t> pattern(uint8_t seed)
{
    std::vector<uint8_t> bytes(k_ripple_buffer_bytes);
    for (uint32_t i = 0; i < bytes.size(); i++)
        bytes[i] = (uint8_t)(seed + i * 7u + (i >> 8) * 13u);
    return bytes;
}

std::vector<uint8_t> as_the_cpu_reads(std::vector<uint8_t> gpu_bytes, uint32_t endian)
{
    if (endian != k_xenos_endian_8in32)
        return gpu_bytes;
    for (size_t i = 0; i + 3 < gpu_bytes.size(); i += 4) {
        std::swap(gpu_bytes[i], gpu_bytes[i + 3]);
        std::swap(gpu_bytes[i + 1], gpu_bytes[i + 2]);
    }
    return gpu_bytes;
}

s_gpu_buffer *uploaded_buffer(const std::vector<uint8_t> &bytes)
{
    s_gpu_buffer *buffer = gpu_buffer_create(g_gpu, (uint32_t)bytes.size(),
                                             k_gpu_buffer_storage | k_gpu_buffer_transfer_src | k_gpu_buffer_transfer_dst,
                                             k_gpu_memory_gpu);
    gpu_buffer_upload(g_gpu, buffer, 0, bytes.data(), (uint32_t)bytes.size());
    return buffer;
}

void end_frame_without_waiting()
{
    end_pass();
    submit_frame(0u);
    g_frame_open = 0;
    g_frames_ended++;
}

void end_frame_and_wait()
{
    if (g_frame_open)
        g_frames_ended++;
    finish_frame();
}

void gpu_writes_export(ExportedMemory &exported, const std::vector<uint8_t> &gpu_bytes)
{
    port_gpu_begin_export(0, exported.memory.data(), k_ripple_buffer_bytes, 128);
    s_xe_export *target = xe_export_for(exported.memory.data(), k_ripple_buffer_bytes, 0, exported.endian);
    target->written = ++g_xe_export_serial;
    s_gpu_buffer *source = uploaded_buffer(gpu_bytes);
    gpu_cmd_copy_buffer(g_gpu, source, 0, target->buffer, 0, k_ripple_buffer_bytes);
    gpu_buffer_retire(g_gpu, source);
}

void gpu_exports(ExportedMemory &exported, const std::vector<uint8_t> &gpu_bytes)
{
    gpu_writes_export(exported, gpu_bytes);
    port_gpu_end_export(0);
}

struct Gate {
    id<MTLSharedEvent> event;
    std::atomic<bool> opened{false};
    std::thread watchdog;

    void open()
    {
        opened.store(true);
        event.signaledValue = 1;
    }

    ~Gate()
    {
        open();
        if (watchdog.joinable())
            watchdog.join();
    }
};

NSMutableArray<id<MTLSharedEvent>> *g_events_outliving_their_frames;

void rest_of_frame_waits_behind(Gate &gate)
{
    MetalBackend &backend = metal(g_gpu);
    gate.event = [backend.device newSharedEvent];
    [g_events_outliving_their_frames addObject:gate.event];
    metal_end_encoders(backend);
    [metal_current_command_buffer(backend) encodeWaitForEvent:gate.event value:1];
    gate.watchdog = std::thread([&gate] {
        for (uint32_t waited = 0; waited < k_gate_watchdog_ms && !gate.opened.load(); waited += 10)
            std::this_thread::sleep_for(std::chrono::milliseconds(10));
        gate.event.signaledValue = 1;
    });
}

struct Lock {
    bool changed_memory;
    bool frame_kept_recording;
    bool returned_before_gate;
};

Lock lock_exported(ExportedMemory &exported, bool read_only, Gate *gate = nullptr)
{
    const uint32_t frame = g_frame_serial;
    const bool was_recording = g_frame_open != 0;
    Lock lock = {};
    lock.changed_memory = port_gpu_buffer_lock(exported.memory.data(), k_ripple_buffer_bytes, read_only ? 1 : 0) != 0;
    lock.frame_kept_recording = was_recording && g_frame_open && g_frame_serial == frame;
    lock.returned_before_gate = gate != nullptr && !gate->opened.load() && gate->event.signaledValue == 0;
    if (lock.changed_memory && lock.frame_kept_recording)
        g_locks_from_snapshot++;
    if (was_recording && !lock.frame_kept_recording) {
        g_locks_stopping_frame++;
        g_frames_ended++;
    }
    return lock;
}

void make_known_to_the_cpu(ExportedMemory &exported)
{
    begin_frame();
    gpu_exports(exported, pattern(1));
    end_frame_without_waiting();
    begin_frame();
    lock_exported(exported, false);
    end_frame_and_wait();
}

void test_lock_reads_what_the_gpu_exported(uint32_t endian, const char *pack)
{
    const std::string name = std::string(pack) + ": ";
    ExportedMemory &exported = exported_memory(endian);
    begin_frame();
    gpu_exports(exported, pattern(10));
    end_frame_without_waiting();
    begin_frame();
    const Lock first = lock_exported(exported, false);
    expect(first.changed_memory && exported.memory == as_the_cpu_reads(pattern(10), endian),
           name + "the first lock of an export reads the GPU's bytes in the CPU's order");
    expect(!first.frame_kept_recording, name + "the first lock of an export stops the frame");
    end_frame_and_wait();

    begin_frame();
    gpu_exports(exported, pattern(20));
    {
        Gate gate;
        rest_of_frame_waits_behind(gate);
        end_frame_without_waiting();
        begin_frame();
        const Lock later = lock_exported(exported, false, &gate);
        expect(later.changed_memory && exported.memory == as_the_cpu_reads(pattern(20), endian),
               name + "a later lock reads the same bytes as the first kind of lock would");
        expect(later.frame_kept_recording == g_snapshots_on,
               name + "a later lock keeps the frame recording only with snapshots on");
        expect(later.returned_before_gate == g_snapshots_on,
               name + "a later lock returns before the rest of the exporting frame only with snapshots on");
    }
    end_frame_and_wait();
}

void test_read_only_locks_repeat()
{
    ExportedMemory &exported = exported_memory(k_xenos_endian_8in32);
    make_known_to_the_cpu(exported);
    begin_frame();
    gpu_exports(exported, pattern(30));
    end_frame_without_waiting();
    begin_frame();
    const Lock first = lock_exported(exported, true);
    const std::vector<uint8_t> after_first = exported.memory;
    const Lock second = lock_exported(exported, true);
    expect(first.changed_memory && after_first == as_the_cpu_reads(pattern(30), exported.endian),
           "a read-only lock reads the GPU's bytes");
    expect(second.changed_memory && exported.memory == after_first, "a second read-only lock reads the same bytes");
    expect(first.frame_kept_recording == g_snapshots_on && second.frame_kept_recording == g_snapshots_on,
           "read-only locks keep the frame recording only with snapshots on");
    end_frame_and_wait();
}

void test_second_export_is_never_stale()
{
    ExportedMemory &exported = exported_memory(k_xenos_endian_8in32);
    make_known_to_the_cpu(exported);
    begin_frame();
    gpu_exports(exported, pattern(40));
    gpu_exports(exported, pattern(50));
    end_frame_without_waiting();
    begin_frame();
    const Lock lock = lock_exported(exported, false);
    expect(lock.changed_memory && exported.memory == as_the_cpu_reads(pattern(50), exported.endian),
           "after a second export in one frame the lock reads the second export's bytes");
    end_frame_and_wait();

    begin_frame();
    gpu_exports(exported, pattern(60));
    end_frame_without_waiting();
    begin_frame();
    gpu_exports(exported, pattern(70));
    end_frame_without_waiting();
    begin_frame();
    const Lock next = lock_exported(exported, false);
    expect(next.changed_memory && exported.memory == as_the_cpu_reads(pattern(70), exported.endian),
           "after an export in a later frame the lock reads the later export's bytes");
    end_frame_and_wait();
}

void test_lock_in_the_exporting_frame()
{
    ExportedMemory &exported = exported_memory(k_xenos_endian_8in32);
    make_known_to_the_cpu(exported);
    begin_frame();
    gpu_exports(exported, pattern(80));
    const Lock lock = lock_exported(exported, false);
    expect(lock.changed_memory && exported.memory == as_the_cpu_reads(pattern(80), exported.endian),
           "a lock in the exporting frame reads the export's bytes");
    expect(!lock.frame_kept_recording, "a lock in the exporting frame stops the frame");
    end_frame_and_wait();
}

s_gpu_image *color_target()
{
    s_gpu_image_desc desc = {};
    desc.view_type = k_gpu_view_2d;
    desc.format = k_gpu_format_r8g8b8a8_unorm;
    desc.width = desc.height = 16;
    desc.depth = desc.mip_levels = desc.array_layers = 1;
    desc.usage = k_gpu_image_color_attachment;
    return gpu_image_create(g_gpu, &desc);
}

constexpr uint32_t k_kernel_stream_register = 0;
constexpr uint32_t k_rounds_by_address = 20;

struct KernelByAddress {
    MetalPipeline pipeline;
    s_shader_pack_file_xenos_def stream_constant;
    s_shader_pack_xenos shader;
};

std::vector<std::unique_ptr<KernelByAddress>> g_kernels;

uint64_t address_of_gpu_copy(ExportedMemory &exported)
{
    begin_frame();
    port_gpu_begin_export(0, exported.memory.data(), k_ripple_buffer_bytes, 128);
    const s_xe_export *copy = xe_export_for(exported.memory.data(), k_ripple_buffer_bytes, 0, exported.endian);
    port_gpu_end_export(0);
    return (uint64_t)copy->address[1] << 32 | copy->address[0];
}

id<MTLComputePipelineState> pipeline_writing(uint64_t address, uint32_t turns, const char *value)
{
    NSString *source = [NSString stringWithFormat:
        @"#include <metal_stdlib>\nusing namespace metal;\n"
         "kernel void write_words(uint i [[thread_position_in_grid]]) {\n"
         "    device uint *words = reinterpret_cast<device uint *>(0x%llxul);\n"
         "    uint x = i;\n"
         "    for (uint turn = 0; turn < %uu; turn++) x = x * 1664525u + 1013904223u;\n"
         "    const uint one = x == 0xdeadbeefu ? 2u : 1u;\n"
         "    words[i] = %s;\n}\n",
        (unsigned long long)address, turns, value];
    id<MTLDevice> device = metal(g_gpu).device;
    id<MTLLibrary> library = [device newLibraryWithSource:source options:nil error:nil];
    return [device newComputePipelineStateWithFunction:[library newFunctionWithName:@"write_words"] error:nil];
}

const KernelByAddress &kernel_writing(ExportedMemory &exported, uint32_t turns, const char *value)
{
    static const uint32_t stream_register = k_kernel_stream_register;
    g_kernels.emplace_back(new KernelByAddress{});
    KernelByAddress &kernel = *g_kernels.back();
    kernel.pipeline.bind_point = k_gpu_bind_compute;
    kernel.pipeline.compute = pipeline_writing(address_of_gpu_copy(exported), turns, value);
    kernel.stream_constant = {k_kernel_stream_register,
                              {1u << 30 | xe_gpu_dword(exported.memory.data()), 0x96u << 23,
                               0x4b0u << 20 | exported.endian, 0x96u << 23}};
    kernel.shader.name = "readback_test kernel";
    kernel.shader.flags = k_shader_pack_xenos_memexport;
    kernel.shader.def_count = 1;
    kernel.shader.defs = &kernel.stream_constant;
    kernel.shader.stream_count = 1;
    kernel.shader.streams = &stream_register;
    return kernel;
}

void dispatch_as_a_memexport_draw(const KernelByAddress &kernel)
{
    static const xe_system system = {};
    static const s_xe_rows_memo no_rows = {};
    const s_gpu_pipeline *pipeline = reinterpret_cast<const s_gpu_pipeline *>(&kernel.pipeline);
    gpu_cmd_memory_barrier(g_gpu);
    if (!xe_bind(pipeline, 0, &system, &kernel.shader, 0, 0, 0, {}, no_rows, 0, 0, 0, 0))
        return;
    gpu_cmd_dispatch(g_gpu, k_ripple_buffer_bytes / 4u / k_metal_compute_threads, 1, 1);
    gpu_cmd_memory_barrier(g_gpu);
}

void export_by_address(ExportedMemory &exported, const KernelByAddress &kernel)
{
    port_gpu_begin_export(0, exported.memory.data(), k_ripple_buffer_bytes, 128);
    dispatch_as_a_memexport_draw(kernel);
    clear_pass_attachments();
    port_gpu_end_export(0);
}

void export_by_address_ending_inside_a_pass(ExportedMemory &exported, const KernelByAddress &kernel, s_gpu_image *target)
{
    port_gpu_begin_export(0, exported.memory.data(), k_ripple_buffer_bytes, 128);
    dispatch_as_a_memexport_draw(kernel);
    gpu_cmd_begin_rendering(g_gpu, &target, 1, 0, 0);
    port_gpu_end_export(0);
    gpu_cmd_end_rendering(g_gpu);
}

void draw_a_pass(s_gpu_image *target)
{
    s_gpu_clear clear = {};
    clear.flags = k_gpu_clear_color;
    clear.color_mask = 1;
    gpu_cmd_begin_rendering(g_gpu, &target, 1, 0, 0);
    gpu_cmd_clear_attachments(g_gpu, &clear, 0, 0);
    end_pass();
    gpu_cmd_end_rendering(g_gpu);
}

void end_frame_as_present_does()
{
#ifndef READBACK_TEST_BASE
    xe_readback_prefetch();
#endif
    end_frame_without_waiting();
}

bool lock_reads_words(ExportedMemory &exported, uint32_t word)
{
    lock_exported(exported, true);
    const std::vector<uint32_t> expected(k_ripple_buffer_bytes / 4u, word);
    return memcmp(exported.memory.data(), expected.data(), k_ripple_buffer_bytes) == 0;
}

uint32_t first_word(const ExportedMemory &exported)
{
    uint32_t word;
    memcpy(&word, exported.memory.data(), sizeof(word));
    return word;
}

void expect_no_stale_round(uint32_t stale, const std::string &what)
{
    expect(stale == 0, what + " (stale " + std::to_string(stale) + " of " + std::to_string(k_rounds_by_address) + ")");
}

void test_two_exports_by_address_in_one_frame()
{
    ExportedMemory &first = exported_memory(0), &second = exported_memory(0);
    s_gpu_image *target = color_target();
    const KernelByAddress &first_kernel = kernel_writing(first, 20000, "words[i] + one");
    const KernelByAddress &second_kernel = kernel_writing(second, 20000, "words[i] + one");
    lock_exported(first, true);
    begin_frame();
    lock_exported(second, true);
    end_frame_and_wait();
    const uint32_t before = first_word(second);
    uint32_t stale = 0;
    for (uint32_t round = 1; round <= k_rounds_by_address; round++) {
        begin_frame();
        export_by_address(first, first_kernel);
        export_by_address(second, second_kernel);
        draw_a_pass(target);
        end_frame_as_present_does();
        begin_frame();
        stale += !lock_reads_words(second, before + round);
        end_frame_and_wait();
        gpu_wait_idle(g_gpu);
    }
    expect_no_stale_round(stale, "the second export by address of a frame is locked with its own bytes");
    gpu_image_destroy(g_gpu, target);
}

void test_export_by_address_copied_in_a_later_frame()
{
    ExportedMemory &exported = exported_memory(0);
    s_gpu_image *target = color_target();
    const KernelByAddress &kernel = kernel_writing(exported, 20000, "words[i] + one");
    lock_exported(exported, true);
    end_frame_and_wait();
    const uint32_t before = first_word(exported);
    uint32_t stale = 0;
    for (uint32_t round = 1; round <= k_rounds_by_address; round++) {
        begin_frame();
        export_by_address_ending_inside_a_pass(exported, kernel, target);
        end_frame_without_waiting();
        begin_frame();
        end_frame_as_present_does();
        begin_frame();
        stale += !lock_reads_words(exported, before + round);
        end_frame_and_wait();
        gpu_wait_idle(g_gpu);
    }
    expect_no_stale_round(stale, "an export copied by a later frame's present is locked with its own bytes");
    gpu_image_destroy(g_gpu, target);
}

void test_fast_export_after_a_slow_one_of_the_frame_before()
{
    ExportedMemory &exported = exported_memory(0);
    const KernelByAddress &slow = kernel_writing(exported, 200000, "one");
    const KernelByAddress &fast = kernel_writing(exported, 1, "one + one");
    lock_exported(exported, true);
    end_frame_and_wait();
    uint32_t stale = 0;
    for (uint32_t round = 1; round <= k_rounds_by_address; round++) {
        begin_frame();
        export_by_address(exported, slow);
        end_frame_as_present_does();
        begin_frame();
        export_by_address(exported, fast);
        end_frame_as_present_does();
        begin_frame();
        stale += !lock_reads_words(exported, 2);
        end_frame_and_wait();
        gpu_wait_idle(g_gpu);
    }
    expect_no_stale_round(stale, "a fast export lands after the slow export of the frame before");
}

void test_export_ending_inside_a_render_pass()
{
    ExportedMemory &exported = exported_memory(k_xenos_endian_8in32);
    make_known_to_the_cpu(exported);
    s_gpu_image *target = color_target();
    begin_frame();
    gpu_writes_export(exported, pattern(90));
    gpu_cmd_begin_rendering(g_gpu, &target, 1, 0, 0);
    port_gpu_end_export(0);
    expect(gpu_rendering(g_gpu, 0, 0) != 0, "an export ending inside a render pass leaves the pass open");
    end_frame_without_waiting();
    begin_frame();
    const Lock lock = lock_exported(exported, false);
    expect(lock.changed_memory && exported.memory == as_the_cpu_reads(pattern(90), exported.endian),
           "after an export that ended inside a render pass the lock reads the export's bytes");
    expect(!lock.frame_kept_recording, "after an export that ended inside a render pass the lock stops the frame");
    end_frame_and_wait();
    gpu_image_destroy(g_gpu, target);
}

void test_render_pass_after_the_export()
{
    ExportedMemory &exported = exported_memory(k_xenos_endian_8in32);
    make_known_to_the_cpu(exported);
    s_gpu_image *target = color_target();
    s_gpu_clear clear = {};
    clear.flags = k_gpu_clear_color;
    begin_frame();
    gpu_exports(exported, pattern(160));
    gpu_cmd_begin_rendering(g_gpu, &target, 1, 0, &clear);
    expect(gpu_rendering(g_gpu, 0, 0) != 0, "a render pass begins after an export");
    end_frame_without_waiting();
    begin_frame();
    const Lock lock = lock_exported(exported, false);
    expect(lock.changed_memory && exported.memory == as_the_cpu_reads(pattern(160), exported.endian),
           "with a render pass after the export the lock reads the export's bytes");
    expect(lock.frame_kept_recording == g_snapshots_on,
           "with a render pass after the export the lock keeps the frame recording only with snapshots on");
    end_frame_and_wait();
    gpu_image_destroy(g_gpu, target);
}

#ifndef READBACK_TEST_BASE
void test_snapshot_taken_at_present()
{
    ExportedMemory &exported = exported_memory(k_xenos_endian_8in32);
    make_known_to_the_cpu(exported);
    s_gpu_image *target = color_target();
    begin_frame();
    gpu_writes_export(exported, pattern(100));
    gpu_cmd_begin_rendering(g_gpu, &target, 1, 0, 0);
    port_gpu_end_export(0);
    end_pass();
    xe_readback_prefetch();
    end_frame_without_waiting();
    begin_frame();
    const Lock lock = lock_exported(exported, false);
    expect(lock.changed_memory && exported.memory == as_the_cpu_reads(pattern(100), exported.endian),
           "a snapshot taken at present gives the export's bytes");
    expect(lock.frame_kept_recording == g_snapshots_on,
           "a snapshot taken at present keeps the frame recording only with snapshots on");
    end_frame_and_wait();
    gpu_image_destroy(g_gpu, target);
}
#endif

void test_cpu_owned_memory_is_left_alone()
{
    ExportedMemory &exported = exported_memory(k_xenos_endian_8in32);
    make_known_to_the_cpu(exported);
    begin_frame();
    gpu_exports(exported, pattern(110));
    end_frame_without_waiting();
    begin_frame();
    lock_exported(exported, false);
    const std::vector<uint8_t> written_by_the_cpu(k_ripple_buffer_bytes, 0x5au);
    exported.memory = written_by_the_cpu;
    const Lock again = lock_exported(exported, false);
    expect(!again.changed_memory && exported.memory == written_by_the_cpu,
           "memory the CPU holds and wrote is not overwritten by a snapshot");
    end_frame_and_wait();
}

void test_streamed_memory_is_left_alone()
{
    ExportedMemory &exported = exported_memory(k_xenos_endian_8in32);
    make_known_to_the_cpu(exported);
    begin_frame();
    gpu_exports(exported, pattern(120));
    end_frame_without_waiting();
    begin_frame();
    const std::vector<uint8_t> streamed(k_ripple_buffer_bytes, 0x3cu);
    exported.memory = streamed;
    port_gpu_memory_streamed(exported.memory.data(), k_ripple_buffer_bytes);
    const Lock lock = lock_exported(exported, false);
    expect(!lock.changed_memory && exported.memory == streamed,
           "memory the pager rewrote over an export is not overwritten by a snapshot");
    end_frame_and_wait();
}

void test_pack_switch_reads_back_and_forgets()
{
    ExportedMemory &exported = exported_memory(k_xenos_endian_8in32);
    make_known_to_the_cpu(exported);
    begin_frame();
    gpu_exports(exported, pattern(130));
    end_frame_and_wait();
    const bool xenos = g_xenos;
    g_xenos = false;
    xe_sync_exports_for_pack_switch();
    g_xenos = xenos;
    expect(exported.memory == as_the_cpu_reads(pattern(130), exported.endian),
           "a pack switch reads the other pack's export back");
    begin_frame();
    const std::vector<uint8_t> written_by_the_cpu(k_ripple_buffer_bytes, 0x77u);
    exported.memory = written_by_the_cpu;
    const Lock lock = lock_exported(exported, false);
    expect(!lock.changed_memory && exported.memory == written_by_the_cpu,
           "after a pack switch no snapshot overwrites the memory");
    end_frame_and_wait();
}

float gpu_ms_of_next_finished_frame(uint64_t frames_finished_before)
{
    s_metal_frame_timings timings = {};
    for (uint32_t waited = 0; waited < 5000; waited++) {
        metal_gpu_frame_timings(g_gpu, &timings);
        if (timings.gpu_frames > frames_finished_before)
            return timings.gpu_frame_ms;
        std::this_thread::sleep_for(std::chrono::milliseconds(1));
    }
    return -1.0f;
}

uint64_t gpu_frames_finished()
{
    s_metal_frame_timings timings = {};
    metal_gpu_frame_timings(g_gpu, &timings);
    return timings.gpu_frames;
}

void record_heavy_copies(s_gpu_buffer *from, s_gpu_buffer *to)
{
    for (uint32_t i = 0; i < k_heavy_copies; i++)
        gpu_cmd_copy_buffer(g_gpu, i & 1 ? to : from, 0, i & 1 ? from : to, 0, k_heavy_buffer_bytes);
}

void test_gpu_time_covers_both_parts()
{
    ExportedMemory &exported = exported_memory(k_xenos_endian_8in32);
    make_known_to_the_cpu(exported);
    const std::vector<uint8_t> megabytes(k_heavy_buffer_bytes, 1u);
    s_gpu_buffer *from = uploaded_buffer(megabytes), *to = uploaded_buffer(megabytes);

    gpu_wait_idle(g_gpu);
    uint64_t finished = gpu_frames_finished();
    begin_frame();
    record_heavy_copies(from, to);
    end_frame_and_wait();
    const float whole_ms = gpu_ms_of_next_finished_frame(finished);

    finished = gpu_frames_finished();
    begin_frame();
    record_heavy_copies(from, to);
    gpu_exports(exported, pattern(140));
    end_frame_and_wait();
    const float split_ms = gpu_ms_of_next_finished_frame(finished);

    begin_frame();
    const Lock lock = lock_exported(exported, false);
    expect(lock.frame_kept_recording == g_snapshots_on, "the heavy frame was split only with snapshots on");
    end_frame_and_wait();
    printf("gpu time: %.2f ms in one part, %.2f ms with the heavy work in the first of two parts\n", whole_ms, split_ms);
    expect(whole_ms > 2.0f, "the heavy copies take measurable GPU time");
    expect(split_ms > whole_ms * 0.5f, "the GPU time of a split frame includes its first part");
    gpu_buffer_destroy(g_gpu, from);
    gpu_buffer_destroy(g_gpu, to);
}

struct LoggedLocks {
    uint32_t from_snapshot, stopping_frame, lines;
    float waited_ms;
    bool names_buffer;
};

LoggedLocks logged_locks(const ExportedMemory &exported)
{
    char buffer_text[64];
    snprintf(buffer_text, sizeof(buffer_text), "%p+%u", (const void *)exported.memory.data(), k_ripple_buffer_bytes);
    LoggedLocks logged = {};
    std::lock_guard<std::mutex> guard(g_log_lock);
    for (const std::string &line : g_log) {
        const size_t at = line.find("export locks: ");
        uint32_t from_snapshot = 0, stopping_frame = 0;
        float waited_ms = 0.0f;
        if (at == std::string::npos ||
            sscanf(line.c_str() + at, "export locks: %u from a snapshot, %u stopped the frame, %f ms waited",
                   &from_snapshot, &stopping_frame, &waited_ms) != 3)
            continue;
        logged.lines++;
        logged.waited_ms += waited_ms;
        logged.from_snapshot += from_snapshot;
        logged.stopping_frame += stopping_frame;
        logged.names_buffer = logged.names_buffer || line.find(buffer_text) != std::string::npos;
    }
    return logged;
}

void end_frames_until_statistics_are_logged()
{
    do {
        begin_frame();
        end_frame_and_wait();
    } while (g_frames_ended % k_frames_between_statistics != 0);
}

void test_statistics_count_every_lock()
{
    end_frames_until_statistics_are_logged();
    ExportedMemory &exported = exported_memory(k_xenos_endian_8in32);
    make_known_to_the_cpu(exported);
    begin_frame();
    gpu_exports(exported, pattern(150));
    end_frame_without_waiting();
    begin_frame();
    lock_exported(exported, false);
    end_frame_and_wait();
    end_frames_until_statistics_are_logged();
    const LoggedLocks logged = logged_locks(exported);
    printf("statistics: %u lines, %u from a snapshot (expected %u), %u stopped the frame (expected %u)\n", logged.lines,
           logged.from_snapshot, g_locks_from_snapshot, logged.stopping_frame, g_locks_stopping_frame);
    expect(logged.lines != 0, "the periodic statistics have a line about export locks");
    expect(logged.from_snapshot == g_locks_from_snapshot, "the statistics count the locks served from a snapshot");
    expect(logged.stopping_frame == g_locks_stopping_frame, "the statistics count the locks that stopped the frame");
    expect(logged.names_buffer, "the statistics name the locked buffer by address and size");
    expect(logged.waited_ms > 0.0f, "the statistics give the time the locks waited");
    expect(g_snapshots_on ? g_locks_from_snapshot != 0 : g_locks_from_snapshot == 0,
           "locks are served from a snapshot only with snapshots on");
}

void test_default_follows_the_pack()
{
    const char *setting = getenv(k_snapshot_switch);
    const bool was_set = setting != nullptr;
    const std::string given = was_set ? setting : "";
    unsetenv(k_snapshot_switch);
    g_xenos = true;
    expect(!xe_readback_prefetch_enabled(), "without the switch a version 3 pack keeps the readback that stops the frame");
    g_xenos = false;
    expect(xe_readback_prefetch_enabled(), "without the switch a version 2 pack reads back from snapshots");
    g_xenos = true;
    if (was_set)
        setenv(k_snapshot_switch, given.c_str(), 1);
}

void end_frames_until_destroyed_buffers_are_released()
{
    for (uint32_t frame = 0; frame < 6; frame++) {
        begin_frame();
        end_frame_and_wait();
    }
    gpu_wait_idle(g_gpu);
}

void test_exports_of_a_skipped_dispatch_are_not_kept()
{
    ExportedMemory &exported = exported_memory(0);
    const KernelByAddress &kernel = kernel_writing(exported, 1, "one");
    const s_gpu_pipeline *pipeline = reinterpret_cast<const s_gpu_pipeline *>(&kernel.pipeline);
    begin_frame();
    s_gpu_buffer *buffer = uploaded_buffer(std::vector<uint8_t>(64));
    __weak id<MTLBuffer> kept = metal_buffer(buffer)->buffer;
    s_gpu_buffer *streams[GPU_XENOS_STREAM_VIEWS] = {};
    s_gpu_buffer *exports[GPU_XENOS_EXPORT_VIEWS] = {buffer};
    gpu_cmd_xenos_bind_memory(g_gpu, pipeline, streams, exports);
    gpu_cmd_bind_pipeline(g_gpu, pipeline);
    gpu_cmd_dispatch(g_gpu, 0, 1, 1);
    gpu_buffer_destroy(g_gpu, buffer);
    end_frame_and_wait();
    end_frames_until_destroyed_buffers_are_released();
    expect(kept == nil, "the export of a dispatch that did not happen is released with its frame");
}

void test_a_copy_into_a_buffer_renews_its_serial()
{
    begin_frame();
    s_gpu_image *image = color_target();
    s_gpu_buffer *source = uploaded_buffer(pattern(170)), *destination = uploaded_buffer(pattern(180));
    const uint64_t source_serial = metal_buffer(source)->content_serial;
    const uint64_t uploaded_serial = metal_buffer(destination)->content_serial;
    gpu_buffer_upload(g_gpu, destination, 0, pattern(190).data(), k_ripple_buffer_bytes);
    const uint64_t second_upload_serial = metal_buffer(destination)->content_serial;
    expect(second_upload_serial > uploaded_serial, "an upload into a buffer renews its content serial");
    gpu_cmd_copy_buffer(g_gpu, source, 0, destination, 0, 0);
    expect(metal_buffer(destination)->content_serial == second_upload_serial, "a copy of no bytes keeps it");
    gpu_cmd_copy_buffer(g_gpu, source, 0, destination, 0, k_ripple_buffer_bytes);
    const uint64_t copied_serial = metal_buffer(destination)->content_serial;
    expect(copied_serial > second_upload_serial, "a copy from a buffer renews the destination's content serial");
    expect(metal_buffer(source)->content_serial == source_serial, "and keeps the source's");
    gpu_cmd_copy_image_to_buffer(g_gpu, image, 0, 0, 0, 0, 16, 16, destination, 0);
    expect(metal_buffer(destination)->content_serial > copied_serial,
           "a copy from an image renews the destination's content serial");
    end_frame_and_wait();
    end_frames_until_destroyed_buffers_are_released();
    gpu_buffer_destroy(g_gpu, source);
    gpu_buffer_destroy(g_gpu, destination);
    gpu_image_destroy(g_gpu, image);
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
    g_xenos = true;
    g_xe_device_addresses = g_gpu->caps.buffer_device_address != 0;
    g_events_outliving_their_frames = [NSMutableArray array];
    return true;
}

bool no_frame_failed()
{
    std::lock_guard<std::mutex> guard(g_log_lock);
    for (const std::string &line : g_log)
        if (line.find(" failed: ") != std::string::npos || line.find("not finished after") != std::string::npos)
            return false;
    return true;
}

}

int main()
{
    using namespace readback_test;
    setvbuf(stdout, nullptr, _IOLBF, 0);
    const char *setting = getenv(k_snapshot_switch);
    g_snapshots_on = setting == nullptr || setting[0] != '0';
    printf("snapshots %s\n", g_snapshots_on ? "on" : "off");
    @autoreleasepool {
        if (start_device()) {
#ifndef READBACK_TEST_BASE
            test_default_follows_the_pack();
#endif
            test_lock_reads_what_the_gpu_exported(k_xenos_endian_8in32, "version 3 byte order");
            test_lock_reads_what_the_gpu_exported(0, "version 2 byte order");
            test_read_only_locks_repeat();
            test_second_export_is_never_stale();
            test_lock_in_the_exporting_frame();
            test_export_ending_inside_a_render_pass();
            test_render_pass_after_the_export();
#ifndef READBACK_TEST_BASE
            test_snapshot_taken_at_present();
#endif
            test_cpu_owned_memory_is_left_alone();
            test_streamed_memory_is_left_alone();
            test_pack_switch_reads_back_and_forgets();
            test_gpu_time_covers_both_parts();
            test_statistics_count_every_lock();
            test_two_exports_by_address_in_one_frame();
            test_export_by_address_copied_in_a_later_frame();
            test_fast_export_after_a_slow_one_of_the_frame_before();
            test_exports_of_a_skipped_dispatch_are_not_kept();
            test_a_copy_into_a_buffer_renews_its_serial();
            expect(no_frame_failed(), "no frame failed or timed out on the GPU");
            gpu_wait_idle(g_gpu);
        }
    }
    printf("%u checks, %u failures\n", g_checks, g_failures);
    return g_failures == 0 ? 0 : 1;
}
