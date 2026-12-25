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
#include <zlib.h>

#include "../../sdk/d3d/metal_internal.h"

struct PackStream {
    const uint8_t *next_in;
    uint32_t avail_in, total_in;
    uint8_t *next_out;
    uint32_t avail_out, total_out;
};

static std::vector<std::string> g_log;
static std::mutex g_log_lock;

static void keep_log_line(const char *text)
{
    std::lock_guard<std::mutex> guard(g_log_lock);
    g_log.push_back(text);
    fputs(text, stdout);
}

extern "C" {
int PORT_MS_ABI z_inflateInit2_(PackStream *stream, int, const char *, int)
{
    stream->total_out = 0;
    return Z_OK;
}
int PORT_MS_ABI z_inflate(PackStream *stream, int)
{
    uLongf bytes = stream->avail_out;
    const int result = uncompress(stream->next_out, &bytes, stream->next_in, stream->avail_in);
    stream->total_out = (uint32_t)bytes;
    stream->avail_out -= (uint32_t)bytes;
    stream->avail_in = 0;
    return result == Z_OK ? Z_STREAM_END : result;
}
int PORT_MS_ABI z_inflateEnd(PackStream *) { return Z_OK; }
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
    const char *setting = getenv("HALO3_METAL_READBACK_SNAPSHOT");
    g_snapshots_on = setting == nullptr || setting[0] != '0';
    printf("snapshots %s\n", g_snapshots_on ? "on" : "off");
    @autoreleasepool {
        if (start_device()) {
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
            expect(no_frame_failed(), "no frame failed or timed out on the GPU");
            gpu_wait_idle(g_gpu);
        }
    }
    printf("%u checks, %u failures\n", g_checks, g_failures);
    return g_failures == 0 ? 0 : 1;
}
