// port/sdk/d3d: the native Metal backend of the GPU seam (gpu_backend.h), core part: creation, caps, the backend
// ops, the frame ring, the upload ring, retirement, the ops table, the default surface / swapchain ops and the
// presentation probe (port_metal_smoke, --metal-smoke). See metal_internal.h for how the Metal files divide the ops.
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <Foundation/Foundation.h>
#include "metal_internal.h"
#include "../../shaders/shader_pack.h"
#include <memory>
#include <new>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <dispatch/dispatch.h>
extern "C" {
#include "../runtime/port_window.h"
#include "../runtime/port_runtime.h"
}

// ---- weak defaults of the sibling files (metal_internal.h): replaced by their strong definitions ----

__attribute__((weak)) void metal_pipeline_fill_ops(s_gpu_backend_ops &) {}
__attribute__((weak)) void metal_pipeline_shutdown(MetalBackend &) {}
__attribute__((weak)) void metal_commands_fill_ops(s_gpu_backend_ops &) {}
__attribute__((weak)) void metal_commands_frame_begin(MetalBackend &, uint32_t) {}
__attribute__((weak)) void metal_commands_frame_end(MetalBackend &, uint32_t) {}
__attribute__((weak)) void metal_commands_shutdown(MetalBackend &) {}
__attribute__((weak)) void metal_present_fill_ops(s_gpu_backend_ops &) {}
__attribute__((weak)) void metal_present_shutdown(MetalBackend &) {}

id<MTLLibrary> metal_fallback_library(MetalBackend &b)
{
    os_unfair_lock_lock(&b.functions_lock);
    id<MTLLibrary> library = b.library;
    static bool searched = false; // one search per process (the backend is made once in the game)
    if (library == nil && !searched) {
        searched = true;
        NSMutableArray<NSString *> *paths = [NSMutableArray array];
        if (const char *env = getenv("HALO3_METALLIB"))
            [paths addObject:[NSString stringWithUTF8String:env]];
        NSString *exe = NSProcessInfo.processInfo.arguments.firstObject;
        if (exe != nil)
            [paths addObject:[exe.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"halo3.metallib"]];
        for (NSString *path in paths) {
            if (![NSFileManager.defaultManager fileExistsAtPath:path])
                continue;
            NSError *error = nil;
            library = [b.device newLibraryWithURL:[NSURL fileURLWithPath:path] error:&error];
            if (library != nil) {
                b.library = library;
                break;
            }
            metal_log_error(b, path.UTF8String, error);
        }
    }
    os_unfair_lock_unlock(&b.functions_lock);
    return library;
}

__attribute__((weak)) id<MTLFunction> metal_shader_function(MetalBackend &b, uint64_t hash,
                                                           MTLFunctionConstantValues *constants)
{
    id<MTLLibrary> library = metal_fallback_library(b);
    if (library == nil)
        return nil;
    NSString *name = [NSString stringWithFormat:@"h3_module_%016llx", (unsigned long long)hash];
    if (constants != nil)
        return [library newFunctionWithName:name constantValues:constants error:nil];
    os_unfair_lock_lock(&b.functions_lock);
    id<MTLFunction> shader = b.functions[@(hash)];
    os_unfair_lock_unlock(&b.functions_lock);
    if (shader == nil) {
        shader = [library newFunctionWithName:name];
        if (shader != nil) {
            os_unfair_lock_lock(&b.functions_lock);
            if (id<MTLFunction> raced = b.functions[@(hash)])
                shader = raced;
            else
                b.functions[@(hash)] = shader;
            os_unfair_lock_unlock(&b.functions_lock);
        }
    }
    return shader;
}

// ---- logging ----

void metal_log(const MetalBackend &b, const char *format, ...)
{
    char text[1024];
    va_list args;
    va_start(args, format);
    int n = vsnprintf(text, sizeof(text) - 1, format, args);
    va_end(args);
    if (n < 0)
        return;
    size_t len = (size_t)n < sizeof(text) - 2 ? (size_t)n : sizeof(text) - 2;
    if (len == 0 || text[len - 1] != '\n')
        text[len++] = '\n';
    text[len] = '\0';
    if (b.log != nullptr)
        b.log(b.log_context, text);
    else
        port_write_error(text);
}

void metal_log_error(const MetalBackend &b, const char *what, NSError *error)
{
    if (error != nil)
        metal_log(b, "metal: %s: %s", what, error.localizedDescription.UTF8String);
}

void metal_report_format(MetalBackend &b, uint32_t gpu_format)
{
    if (gpu_format >= k_gpu_format_count || (metal_format_info(gpu_format).flags & k_metal_format_approx) == 0)
        return;
    uint32_t &word = b.formats_reported[gpu_format / 32];
    const uint32_t bit = 1u << (gpu_format % 32);
    if ((__atomic_fetch_or(&word, bit, __ATOMIC_RELAXED) & bit) != 0)
        return;
    metal_log(b, "metal: %s has no Metal equivalent; using the nearest format (%u)", gpu_format_name(gpu_format),
              (unsigned)metal_format(gpu_format));
}

// ---- encoders, submission, rings, retirement, timing ----

extern "C" void *objc_autoreleasePoolPush(void);
extern "C" void objc_autoreleasePoolPop(void *pool);

uint64_t metal_now_ns() { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

id<MTLCommandBuffer> metal_current_command_buffer(MetalBackend &b) { return b.recording ? b.command_buffer : nil; }

void metal_end_encoders(MetalBackend &b)
{
    if (b.render_encoder != nil) {
        [b.render_encoder endEncoding];
        b.render_encoder = nil;
    }
    if (b.compute_encoder != nil) {
        [b.compute_encoder endEncoding];
        b.compute_encoder = nil;
    }
    if (b.blit_encoder != nil) {
        [b.blit_encoder endEncoding];
        b.blit_encoder = nil;
    }
    b.rendering = 0;
    b.rendering_width = b.rendering_height = 0;
}

id<MTLBlitCommandEncoder> metal_blit_encoder(MetalBackend &b)
{
    if (!b.recording || b.command_buffer == nil)
        return nil;
    if (b.blit_encoder == nil) {
        metal_end_encoders(b);
        b.blit_encoder = [b.command_buffer blitCommandEncoder];
    }
    return b.blit_encoder;
}

id<MTLComputeCommandEncoder> metal_compute_encoder(MetalBackend &b)
{
    if (!b.recording || b.command_buffer == nil)
        return nil;
    if (b.compute_encoder == nil) {
        metal_end_encoders(b);
        b.compute_encoder = [b.command_buffer computeCommandEncoder];
    }
    return b.compute_encoder;
}

// The frame's uploads: one command buffer with one blit encoder, made on the first upload of the frame and committed
// by frame_end ahead of the frame's own command buffer.
id<MTLBlitCommandEncoder> metal_upload_blit_encoder(MetalBackend &b)
{
    if (!b.recording)
        return nil;
    if (b.upload_encoder == nil) {
        b.upload_command_buffer = [b.queue commandBufferWithDescriptor:b.command_buffer_descriptor];
        if (b.upload_command_buffer == nil)
            return nil;
        b.upload_command_buffer.label = @"halo3 uploads";
        b.upload_encoder = [b.upload_command_buffer blitCommandEncoder];
    }
    __atomic_fetch_add(&b.stats.deferred_uploads, 1u, __ATOMIC_RELAXED);
    return b.upload_encoder;
}

// Off the hot path only (start-up uploads outside a frame, readbacks): waits for the GPU.
gpu_result metal_submit_immediate(MetalBackend &b, void (^record)(id<MTLCommandBuffer> commands))
{
    @autoreleasepool {
        id<MTLCommandBuffer> commands = [b.queue commandBuffer];
        if (commands == nil)
            return k_gpu_device_lost;
        record(commands);
        [commands commit];
        [commands waitUntilCompleted];
        __atomic_fetch_add(&b.stats.immediate_submits, 1u, __ATOMIC_RELAXED);
        if (commands.status == MTLCommandBufferStatusError) {
            metal_log_error(b, "an immediate submission failed", commands.error);
            return k_gpu_device_lost;
        }
        return k_gpu_ok;
    }
}

// Whether frame_event reached `value` (waiting up to k_metal_wait_timeout_ms). waitUntilSignaledValue is macOS 14:
// probed with respondsToSelector (no @available here: the stage-1 link lacks __isPlatformVersionAtLeast), else a
// listener notification and a semaphore.
static bool event_reached(MetalBackend &b, uint64_t value)
{
    if (value == 0 || b.frame_event.signaledValue >= value)
        return true;
    if ([b.frame_event respondsToSelector:@selector(waitUntilSignaledValue:timeoutMS:)]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wunguarded-availability"
#pragma clang diagnostic ignored "-Wunguarded-availability-new"
        return [b.frame_event waitUntilSignaledValue:value timeoutMS:k_metal_wait_timeout_ms];
#pragma clang diagnostic pop
    }
    dispatch_semaphore_t reached = dispatch_semaphore_create(0);
    [b.frame_event notifyListener:b.event_listener atValue:value block:^(id<MTLSharedEvent>, uint64_t) {
        dispatch_semaphore_signal(reached);
    }];
    return dispatch_semaphore_wait(reached, dispatch_time(DISPATCH_TIME_NOW,
                                                          (int64_t)k_metal_wait_timeout_ms * (int64_t)NSEC_PER_MSEC)) == 0;
}

gpu_result metal_wait_slot(MetalBackend &b, uint32_t slot)
{
    if (slot >= b.frame_count)
        return k_gpu_error;
    MetalFrame &frame = b.frames[slot];
    if (!event_reached(b, frame.serial)) {
        metal_log(b, "metal: frame %llu (slot %u) not finished after %u ms", (unsigned long long)frame.serial, slot,
                  k_metal_wait_timeout_ms);
        return k_gpu_device_lost;
    }
    return frame.failed.load(std::memory_order_acquire) ? k_gpu_device_lost : k_gpu_ok;
}

static void retire_flush(MetalBackend &b, MetalFrame &frame)
{
    // destroy() may retire again (a render target's images): swap the list out first
    std::vector<MetalRetired> list;
    list.swap(frame.retired);
    for (const MetalRetired &r : list)
        r.destroy(b, r.object);
    [frame.retired_objects removeAllObjects];
}

void metal_retire_call(MetalBackend &b, void (*destroy)(MetalBackend &b, void *object), void *object)
{
    if (object == nullptr || destroy == nullptr)
        return;
    b.frames[b.frame_index].retired.push_back(MetalRetired{destroy, object});
}

void metal_retire_object(MetalBackend &b, id object)
{
    if (object != nil)
        [b.frames[b.frame_index].retired_objects addObject:object];
}

// The slot's GPU work is done: start over, keeping the regular chunks its last frame reached and dropping the rest
// (so a burst - a level load's textures - does not stay resident).
static void ring_reset(MetalRing &r)
{
    const size_t keep = r.chunks.empty() ? 0 : (size_t)r.current + 1;
    size_t kept = 0;
    for (size_t i = 0; i < r.chunks.size(); i++)
        if (i < keep && r.chunks[i].length == r.chunk_size)
            r.chunks[kept++] = r.chunks[i];
    r.chunks.resize(kept);
    r.current = 0;
    r.cursor = 0;
    r.used = 0;
}

static size_t ring_bytes(const MetalRing &r)
{
    size_t total = 0;
    for (id<MTLBuffer> chunk : r.chunks)
        total += chunk.length;
    return total;
}

static bool ring_alloc(MetalBackend &b, MetalRing &r, size_t size, size_t alignment, MetalUploadAllocation *out)
{
    if (!b.recording)
        return false; // the slot may still be in use by the GPU
    if (alignment == 0)
        alignment = k_metal_uniform_alignment;
    for (;;) {
        if (r.current < r.chunks.size()) {
            id<MTLBuffer> chunk = r.chunks[r.current];
            const size_t length = chunk.length;
            const size_t start = (r.cursor + alignment - 1) & ~(alignment - 1);
            if (start <= length && size <= length - start) {
                r.cursor = start + size;
                r.used += size;
                out->buffer = chunk;
                out->offset = start;
                out->cpu = (uint8_t *)chunk.contents + start;
                out->gpu_address = chunk.gpuAddress + start;
                return true;
            }
            r.current++;
            r.cursor = 0;
            continue;
        }
        // a new chunk: regular, or sized to an oversized request (1 MB steps; released at the slot's next reset)
        const size_t mb = (size_t)1 << 20;
        const size_t length = size <= r.chunk_size ? r.chunk_size : (size + mb - 1) & ~(mb - 1);
        id<MTLBuffer> chunk = [b.device newBufferWithLength:length
                                                    options:MTLResourceStorageModeShared |
                                                            MTLResourceCPUCacheModeWriteCombined |
                                                            MTLResourceHazardTrackingModeUntracked];
        if (chunk == nil) {
            metal_log(b, "metal: a %zu-byte ring chunk could not be made", length);
            return false;
        }
        __atomic_fetch_add(&b.stats.memory_allocations, 1u, __ATOMIC_RELAXED);
        r.chunks.push_back(chunk);
        r.current = (uint32_t)r.chunks.size() - 1;
        r.cursor = 0;
    }
}

bool metal_upload_alloc(MetalBackend &b, size_t size, size_t alignment, MetalUploadAllocation *out)
{
    return ring_alloc(b, b.frames[b.frame_index].upload, size, alignment, out);
}

bool metal_staging_alloc(MetalBackend &b, size_t size, size_t alignment, MetalUploadAllocation *out)
{
    return ring_alloc(b, b.frames[b.frame_index].staging, size, alignment, out);
}

extern "C" int metal_gpu_frame_timings(const s_gpu_backend *gpu, s_metal_frame_timings *out)
{
    if (gpu == nullptr || gpu->caps.kind != k_gpu_backend_metal)
        return 0;
    *out = metal(gpu).timings;
    return 1;
}

static float ms_between(uint64_t from_ns, uint64_t to_ns) { return to_ns > from_ns ? (float)(to_ns - from_ns) * 1e-6f : 0.0f; }
static float average(float avg, float value) { return avg <= 0.0f ? value : avg + (value - avg) * (1.0f / 16.0f); }


// ---- the backend ops ----

namespace {

MetalBackend &state(s_gpu_backend *gpu) { return metal(gpu); }

gpu_result op_wait_idle(s_gpu_backend *gpu)
{
    MetalBackend &b = state(gpu);
    gpu_result result = k_gpu_ok;
    for (uint32_t i = 0; i < b.frame_count; i++)
        if (metal_wait_slot(b, i) != k_gpu_ok)
            result = k_gpu_device_lost;
    return result;
}

void op_destroy(s_gpu_backend *gpu)
{
    MetalBackend *b = &state(gpu);
    if (b->recording) {
        // a frame left open: submit it without presenting
        metal_end_encoders(*b);
        if (b->upload_encoder != nil) {
            [b->upload_encoder endEncoding];
            [b->upload_command_buffer commit];
        }
        MetalFrame &frame = b->frames[b->frame_index];
        [b->command_buffer encodeSignalEvent:b->frame_event value:frame.serial];
        [b->command_buffer commit];
        frame.submitted = b->command_buffer;
        b->command_buffer = b->upload_command_buffer = nil;
        b->upload_encoder = nil;
        b->recording = 0;
        if (b->autorelease_pool != nullptr) {
            objc_autoreleasePoolPop(b->autorelease_pool);
            b->autorelease_pool = nullptr;
        }
    }
    op_wait_idle(gpu);
    @autoreleasepool {
        // completion handlers touch the backend: let the queue's handlers drain (they run in commit order)
        for (uint32_t i = 0; i < b->frame_count; i++)
            [b->frames[i].submitted waitUntilCompleted];
        dispatch_semaphore_t drained = dispatch_semaphore_create(0);
        id<MTLCommandBuffer> last = [b->queue commandBuffer];
        [last addCompletedHandler:^(id<MTLCommandBuffer>) { dispatch_semaphore_signal(drained); }];
        [last commit];
        dispatch_semaphore_wait(drained, dispatch_time(DISPATCH_TIME_NOW, (int64_t)k_metal_wait_timeout_ms * (int64_t)NSEC_PER_MSEC));
    }
    metal_present_shutdown(*b);
    metal_commands_shutdown(*b);
    metal_pipeline_shutdown(*b);
    for (bool again = true; again;) { // a destroy may retire more (into the current slot)
        again = false;
        for (uint32_t i = 0; i < b->frame_count; i++)
            if (!b->frames[i].retired.empty() || b->frames[i].retired_objects.count != 0) {
                retire_flush(*b, b->frames[i]);
                again = true;
            }
    }
    metal_state_caches_destroy(b->state_caches);
    delete b;
}

// The pipeline cache blob: T8b may override with an MTLBinaryArchive; the default is an empty blob.
gpu_result op_get_pipeline_cache(s_gpu_backend *, void *, size_t *size)
{
    *size = 0;
    return k_gpu_ok;
}

uint32_t op_pipelines_created(const s_gpu_backend *gpu) { return metal(gpu).pipelines_created.load(); }
uint32_t op_frame_index(const s_gpu_backend *gpu) { return metal(gpu).frame_index; }
uint32_t op_view_epoch(const s_gpu_backend *gpu) { return metal(gpu).view_epoch.load(); }

// gpu_frame_ms: the last finished frame's GPU time (GPUEndTime - GPUStartTime of its upload and frame command
// buffers); the CPU side is in metal_gpu_frame_timings.
void op_get_stats(const s_gpu_backend *gpu, s_gpu_stats *out)
{
    const MetalBackend &b = metal(gpu);
    *out = b.stats;
    out->gpu_frame_ms = b.timings.gpu_frames != 0 ? b.timings.gpu_frame_ms : -1.0f;
}

int op_rendering(const s_gpu_backend *gpu, uint32_t *out_width, uint32_t *out_height)
{
    const MetalBackend &b = metal(gpu);
    if (out_width != nullptr)
        *out_width = b.rendering_width;
    if (out_height != nullptr)
        *out_height = b.rendering_height;
    return b.rendering != 0;
}

int op_occlusion_active(const s_gpu_backend *gpu) { return metal(gpu).occlusion_active != 0; }

// Metal has no device-loss checkpoints (caps.checkpoints 0): the describer is kept for the log only.
void op_set_checkpoint_describe(s_gpu_backend *gpu, gpu_checkpoint_describe_function describe, void *context)
{
    MetalBackend &b = state(gpu);
    b.checkpoint_describe = describe;
    b.checkpoint_context = context;
}

// ---- frames ----

// Advances to the next slot, waits (frame_event) for its previous frame, destroys what was retired there, resets its
// rings and opens its command buffer (the Vulkan backend's order: gpu_frame_index is the recording slot from begin
// until the next begin). The frame runs inside one autorelease pool, popped by frame_end.
gpu_result op_frame_begin(s_gpu_backend *gpu)
{
    MetalBackend &b = state(gpu);
    if (b.recording) {
        metal_log(b, "metal: frame_begin inside a frame");
        return k_gpu_error;
    }
    b.autorelease_pool = objc_autoreleasePoolPush();
    const uint64_t asked = metal_now_ns();
    const uint32_t slot = (b.frame_index + 1) % b.frame_count;
    b.frame_index = slot;
    MetalFrame &frame = b.frames[slot];
    const gpu_result waited = metal_wait_slot(b, slot);
    const uint64_t begun = metal_now_ns();
    retire_flush(b, frame);
    ring_reset(frame.upload);
    ring_reset(frame.staging);
    if (waited == k_gpu_ok) {
        metal_commands_frame_begin(b, slot);
        b.command_buffer = [b.queue commandBufferWithDescriptor:b.command_buffer_descriptor];
    }
    if (waited != k_gpu_ok || b.command_buffer == nil) {
        if (waited == k_gpu_ok)
            metal_log(b, "metal: no command buffer for frame slot %u", slot);
        objc_autoreleasePoolPop(b.autorelease_pool);
        b.autorelease_pool = nullptr;
        return waited != k_gpu_ok ? waited : k_gpu_device_lost;
    }
    b.command_buffer.label = @"halo3 frame";
    frame.serial = ++b.frame_serial;
    frame.failed.store(0, std::memory_order_relaxed);
    b.drawable_presented = 0;
    b.recording = 1;
    // CPU timings
    s_metal_frame_timings &t = b.timings;
    t.cpu_wait_ms = ms_between(asked, begun);
    t.avg_cpu_wait_ms = average(t.avg_cpu_wait_ms, t.cpu_wait_ms);
    if (b.frame_begun_ns != 0) {
        t.cpu_frame_ms = ms_between(b.frame_begun_ns, begun);
        t.avg_cpu_frame_ms = average(t.avg_cpu_frame_ms, t.cpu_frame_ms);
    }
    b.previous_begin_ns = b.frame_begun_ns;
    b.frame_begun_ns = begun;
    return k_gpu_ok;
}

void log_timings(const MetalBackend &b)
{
    const s_metal_frame_timings &t = b.timings;
    metal_log(b,
              "metal: frame %llu: %.1f fps | cpu frame %.2f ms, record %.2f ms, gpu wait %.2f ms | gpu %.2f ms | "
              "upload %.0f KB, staging %.0f KB, rings %.1f MB | %u deferred uploads, %u immediate submits",
              (unsigned long long)t.frames, t.avg_cpu_frame_ms > 0.0f ? 1000.0f / t.avg_cpu_frame_ms : 0.0f,
              t.avg_cpu_frame_ms, t.avg_cpu_record_ms, t.avg_cpu_wait_ms, t.avg_gpu_frame_ms,
              t.upload_bytes / 1024.0, t.staging_bytes / 1024.0, t.ring_bytes / (1024.0 * 1024.0),
              b.stats.deferred_uploads, b.stats.immediate_submits);
}

// Ends the open encoders, commits the frame's uploads, schedules the acquired drawable (when present was not called
// inside the frame), signals frame_event with the frame's serial and commits. No CPU wait unless `wait`.
gpu_result op_frame_end(s_gpu_backend *gpu, uint32_t wait)
{
    MetalBackend &b = state(gpu);
    if (!b.recording) {
        metal_log(b, "metal: frame_end outside a frame");
        return k_gpu_error;
    }
    const uint32_t slot = b.frame_index;
    MetalFrame *frame = &b.frames[slot];
    metal_commands_frame_end(b, slot);
    metal_end_encoders(b);
    id<MTLCommandBuffer> uploads = nil;
    if (b.upload_encoder != nil) {
        [b.upload_encoder endEncoding];
        uploads = b.upload_command_buffer;
        [uploads commit]; // ahead of the frame: textures are hazard-tracked, so its reads wait for these blits
    }
    b.upload_encoder = nil;
    b.upload_command_buffer = nil;
    id<MTLCommandBuffer> commands = b.command_buffer;
    if (b.drawable != nil && !b.drawable_presented) {
        [commands presentDrawable:b.drawable];
        b.drawable_presented = 1;
    }
    const uint64_t serial = frame->serial;
    [commands encodeSignalEvent:b.frame_event value:serial];
    MetalBackend *backend = &b;
    [commands addCompletedHandler:^(id<MTLCommandBuffer> done) {
        double ms = (done.GPUEndTime - done.GPUStartTime) * 1000.0;
        bool failed = done.status == MTLCommandBufferStatusError;
        if (uploads != nil) {
            if (uploads.status == MTLCommandBufferStatusCompleted)
                ms += (uploads.GPUEndTime - uploads.GPUStartTime) * 1000.0;
            failed = failed || uploads.status == MTLCommandBufferStatusError;
        }
        if (failed) {
            frame->failed.store(1, std::memory_order_release);
            NSError *error = done.error != nil ? done.error : uploads.error;
            metal_log(*backend, "metal: frame %llu failed: %s", (unsigned long long)serial,
                      error != nil ? error.localizedDescription.UTF8String : "unknown error");
            if (backend->frame_event.signaledValue < serial)
                backend->frame_event.signaledValue = serial; // the GPU may not reach its signal: release waiters
        }
        const float gpu_ms = ms > 0.0 ? (float)ms : -1.0f;
        frame->gpu_ms.store(gpu_ms, std::memory_order_relaxed);
        if (gpu_ms >= 0.0f) {
            s_metal_frame_timings &t = backend->timings;
            t.gpu_frame_ms = gpu_ms;
            t.avg_gpu_frame_ms = average(t.avg_gpu_frame_ms, gpu_ms);
            t.gpu_frames++;
        }
    }];
    [commands commit];
    frame->submitted = commands;
    b.command_buffer = nil;
    b.recording = 0;
    b.drawable = nil;
    // CPU timings and the periodic log
    s_metal_frame_timings &t = b.timings;
    t.frames++;
    t.cpu_record_ms = ms_between(b.frame_begun_ns, metal_now_ns());
    t.avg_cpu_record_ms = average(t.avg_cpu_record_ms, t.cpu_record_ms);
    t.upload_bytes = frame->upload.used;
    t.staging_bytes = frame->staging.used;
    if (b.stats_log && t.frames % 120 == 0) {
        size_t rings = 0;
        for (uint32_t i = 0; i < b.frame_count; i++)
            rings += ring_bytes(b.frames[i].upload) + ring_bytes(b.frames[i].staging);
        t.ring_bytes = rings;
        log_timings(b);
    }
    if (b.autorelease_pool != nullptr) {
        objc_autoreleasePoolPop(b.autorelease_pool);
        b.autorelease_pool = nullptr;
    }
    return wait ? metal_wait_slot(b, slot) : k_gpu_ok;
}

gpu_result op_frame_wait(s_gpu_backend *gpu, uint32_t slot)
{
    MetalBackend &b = state(gpu);
    if (slot >= b.frame_count)
        return k_gpu_error;
    if (b.recording && slot == b.frame_index)
        return k_gpu_not_ready; // not submitted yet
    return metal_wait_slot(b, slot);
}


// ---- default presentation (T8d may replace) ----

gpu_result op_surface_create(s_gpu_backend *gpu, uint32_t system, void *, uintptr_t native)
{
    if (system != k_gpu_window_system_metal || !native)
        return k_gpu_unsupported;
    MetalBackend &b = state(gpu);
    b.layer = (__bridge CAMetalLayer *)(void *)native;
    b.layer.device = b.device;
    b.layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    b.layer.framebufferOnly = NO; // the probe reads one pixel back; blits copy into it
    return k_gpu_ok;
}

void op_surface_destroy(s_gpu_backend *gpu)
{
    MetalBackend &b = state(gpu);
    b.drawable = nil;
    b.layer = nil;
}

gpu_result op_swapchain_create(s_gpu_backend *gpu, uint32_t width, uint32_t height, uint32_t vsync)
{
    MetalBackend &b = state(gpu);
    if (!b.layer)
        return k_gpu_surface_lost;
    b.vsync = vsync;
    b.layer.displaySyncEnabled = vsync != 0;
    b.layer.maximumDrawableCount = 3; // triple buffering to match 3 frames in flight
    if (width != 0 && height != 0)
        b.layer.drawableSize = CGSizeMake(width, height);
    return k_gpu_ok;
}

void op_swapchain_destroy(s_gpu_backend *gpu) { state(gpu).drawable = nil; }

gpu_result op_swapchain_acquire(s_gpu_backend *gpu, uint32_t *index)
{
    MetalBackend &b = state(gpu);
    if (!b.layer)
        return k_gpu_surface_lost;
    b.drawable = [b.layer nextDrawable];
    if (!b.drawable)
        return k_gpu_not_ready;
    b.drawable_presented = 0;
    if (index != nullptr)
        *index = b.frame_index;
    return k_gpu_ok;
}

// Inside a frame (the probe): presented when the frame's commands finish. After gpu_frame_end (the frontend's order):
// frame_end already scheduled it.
gpu_result op_swapchain_present(s_gpu_backend *gpu)
{
    MetalBackend &b = state(gpu);
    if (b.recording && b.drawable != nil && !b.drawable_presented) {
        [b.command_buffer presentDrawable:b.drawable];
        b.drawable_presented = 1;
        return k_gpu_ok;
    }
    return b.drawable_presented ? k_gpu_ok : k_gpu_error;
}

// A Xenos module (h3_module_<hash64>) through the shader library provider; T8b may replace the op. The handle is the
// MTLFunction, kept alive by MetalBackend::functions (the default provider caches every function it returns).
gpu_shader op_pack_xenos_module(s_gpu_backend *gpu, s_shader_pack *pack, uint32_t index)
{
    if (shader_pack_version(pack) != SHADER_PACK_VERSION_XENOS || index >= shader_pack_module_count(pack))
        return GPU_NULL_HANDLE;
    MetalBackend &b = state(gpu);
    const uint64_t key = shader_pack_module_hash(pack, index);
    id<MTLFunction> shader = metal_shader_function(b, key, nil);
    if (shader == nil)
        return GPU_NULL_HANDLE;
    os_unfair_lock_lock(&b.functions_lock);
    if (b.functions[@(key)] == nil)
        b.functions[@(key)] = shader; // the handle must outlive this call
    os_unfair_lock_unlock(&b.functions_lock);
    return (gpu_shader)(__bridge void *)shader;
}

const s_gpu_backend_ops &operations()
{
    static const s_gpu_backend_ops ops = [] {
        s_gpu_backend_ops o = {};
        // backend (format_storage / format_blendable_filterable: metal_resources.mm)
        o.destroy = op_destroy;
        o.wait_idle = op_wait_idle;
        o.get_pipeline_cache = op_get_pipeline_cache;
        o.pipelines_created = op_pipelines_created;
        o.frame_index = op_frame_index;
        o.view_epoch = op_view_epoch;
        o.get_stats = op_get_stats;
        o.rendering = op_rendering;
        o.occlusion_active = op_occlusion_active;
        o.set_checkpoint_describe = op_set_checkpoint_describe;
        // frames
        o.frame_begin = op_frame_begin;
        o.frame_end = op_frame_end;
        o.frame_wait = op_frame_wait;
        // presentation defaults
        o.surface_create = op_surface_create;
        o.surface_destroy = op_surface_destroy;
        o.swapchain_create = op_swapchain_create;
        o.swapchain_destroy = op_swapchain_destroy;
        o.swapchain_acquire = op_swapchain_acquire;
        o.swapchain_present = op_swapchain_present;
        o.pack_xenos_module = op_pack_xenos_module;
        // resources, then the sibling files (later fills may override)
        metal_resources_fill_ops(o);
        metal_pipeline_fill_ops(o);
        metal_commands_fill_ops(o);
        metal_present_fill_ops(o);
        return o;
    }();
    return ops;
}

// Names the first op left NULL (the build has not got every sibling file yet).
void report_missing_ops(const MetalBackend &b, const s_gpu_backend_ops &ops)
{
    static const char *const k_names[] = {
        "destroy", "wait_idle", "get_pipeline_cache", "pipelines_created", "frame_index", "view_epoch", "get_stats",
        "rendering", "occlusion_active", "set_checkpoint_describe", "format_storage", "format_blendable_filterable",
        "buffer_create", "buffer_destroy", "buffer_retire", "buffer_mapped", "buffer_invalidate", "buffer_download",
        "buffer_upload", "buffer_device_address", "image_create", "image_destroy", "image_retire", "image_get_desc",
        "image_view", "image_sampled_view", "image_array_view", "image_swizzled_view", "image_upload",
        "sampler_create", "sampler_destroy", "pack_shader_module", "pack_xenos_module", "pack_release",
        "pack_graphics_pipeline", "pack_compute_pipeline", "xenos_layout", "graphics_pipeline_create_stages",
        "compute_pipeline_create_handle", "pipeline_adopt", "pipeline_destroy", "pipeline_bind_layout",
        "pipeline_vertex_streams", "pipeline_library_vertex_input", "pipeline_library_pre_rasterization",
        "pipeline_library_fragment_shader", "pipeline_library_fragment_output", "pipeline_library_destroy",
        "pipeline_link", "pipeline_link_handle", "pipeline_replace", "graphics_state_static_key",
        "bind_group_allocate", "bind_group_free", "bind_groups_reset_cached", "bind_write_buffer",
        "bind_write_image", "bind_write_sampler", "bind_write_textures", "frame_begin", "frame_end", "frame_wait",
        "render_target_create", "render_target_destroy", "render_target_get_info", "render_target_color_image",
        "render_target_read", "cmd_begin_rendering", "cmd_end_rendering", "cmd_clear_attachments", "cmd_copy_image",
        "cmd_copy_depth", "cmd_copy_rects", "cmd_set_viewport", "cmd_set_scissor", "cmd_bind_pipeline",
        "cmd_bind_group", "cmd_bind_group_pair", "cmd_bind_vertex_buffer", "cmd_bind_index_buffer",
        "cmd_xenos_bind_memory", "cmd_draw", "cmd_draw_indexed", "cmd_dispatch", "cmd_memory_barrier",
        "cmd_copy_buffer", "cmd_copy_buffer_to_image", "cmd_copy_image_to_buffer", "cmd_readback", "cmd_checkpoint",
        "cmd_reinterpret_7e3", "cmd_convert_pwl", "cmd_downscale_image", "cmd_pack_depth_stencil",
        "cmd_apply_display_gamma", "cmd_scale_image_rect", "occlusion_begin", "occlusion_end", "occlusion_result",
        "surface_create", "surface_destroy", "swapchain_create", "swapchain_destroy", "swapchain_acquire",
        "cmd_blit_to_swapchain", "swapchain_present",
    };
    static_assert(sizeof(k_names) / sizeof(k_names[0]) == sizeof(s_gpu_backend_ops) / sizeof(void *),
                  "a name per op of s_gpu_backend_ops");
    const void *const *slots = reinterpret_cast<const void *const *>(&ops);
    uint32_t missing = 0;
    const char *first = nullptr;
    for (size_t i = 0; i < sizeof(k_names) / sizeof(k_names[0]); i++)
        if (slots[i] == nullptr && missing++ == 0)
            first = k_names[i];
    if (missing != 0)
        metal_log(b, "metal: %u of %zu ops not implemented yet (first: %s)", missing,
                  sizeof(k_names) / sizeof(k_names[0]), first);
}

} // namespace

extern "C" gpu_result metal_gpu_backend_create(const s_gpu_backend_create_info *info, s_gpu_backend **out)
{
    *out = nullptr;
    std::unique_ptr<MetalBackend> m(new (std::nothrow) MetalBackend{});
    if (!m)
        return k_gpu_out_of_memory;
    MetalBackend &b = *m;
    b.log = info->log;
    b.log_context = info->log_context;
    b.presentation_only = info->presentation_only;
    b.compile_only = info->compile_only;
    b.device = MTLCreateSystemDefaultDevice();
    if (b.device == nil) {
        metal_log(b, "metal: no Metal device");
        return k_gpu_unsupported;
    }
    // Argument buffers tier 2 hold the Xenos bind groups (128 images + 192 samplers), Metal 3 gives gpuAddress /
    // gpuResourceID, unified memory makes every buffer shared.
    if (![b.device supportsFamily:MTLGPUFamilyMetal3] || !b.device.hasUnifiedMemory ||
        b.device.argumentBuffersSupport < MTLArgumentBuffersTier2) {
        metal_log(b, "metal: %s lacks Metal 3, unified memory or argument buffers tier 2", b.device.name.UTF8String);
        return k_gpu_unsupported;
    }
    uint32_t frames = info->frames_in_flight != 0 ? info->frames_in_flight : k_metal_frames_default;
    frames = frames < k_metal_frames_min ? k_metal_frames_min : frames > k_metal_frames_max ? k_metal_frames_max : frames;
    b.frame_count = frames;
    b.frame_index = frames - 1; // the first frame_begin records slot 0
    // macOS 14+. Not @available: the stage-1 link has no compiler-rt __isPlatformVersionAtLeast (a stub that aborts).
    if ([b.device respondsToSelector:@selector(supports32BitFloatFiltering)])
        b.float32_filtering = [(id)b.device supports32BitFloatFiltering] ? 1u : 0u;
    b.queue = [b.device newCommandQueueWithMaxCommandBufferCount:16];
    b.frame_event = [b.device newSharedEvent];
    b.event_listener = [[MTLSharedEventListener alloc]
        initWithDispatchQueue:dispatch_queue_create("halo3.metal.frames", DISPATCH_QUEUE_SERIAL)];
    b.command_buffer_descriptor = [MTLCommandBufferDescriptor new];
    b.command_buffer_descriptor.retainedReferences = NO; // lifetimes are the seam's (destroy when done / retire)
    b.state_caches = metal_state_caches_create();
    if (!b.queue || !b.frame_event || !b.event_listener || !b.command_buffer_descriptor || !b.state_caches)
        return k_gpu_out_of_memory;
    b.queue.label = @"halo3";
    b.frame_event.label = @"halo3 frames";
    for (uint32_t i = 0; i < frames; i++) {
        b.frames[i].retired_objects = [NSMutableArray array];
        b.frames[i].upload.chunk_size = k_metal_upload_chunk;   // chunks made on first use
        b.frames[i].staging.chunk_size = k_metal_staging_chunk;
    }
    b.functions = [NSMutableDictionary dictionary];
    const char *stats = getenv("HALO3_METAL_STATS");
    b.stats_log = stats != nullptr && stats[0] != '\0' && stats[0] != '0' ? 1u : 0u;

    s_gpu_caps &caps = b.base.caps;
    caps.kind = k_gpu_backend_metal;
    caps.name = "metal";
    caps.api_name = "Metal";
    caps.api_major = 3;
    caps.api_minor = 0;
    snprintf(caps.device_name, sizeof(caps.device_name), "%s", b.device.name.UTF8String);
    // The frontend refuses a pack whose module format differs (vulkan_device.cpp): Metal takes the ABI 5 Xenos SPIR-V
    // pack and resolves each module to its h3_module_<hash64> function (metal_shader_function).
    caps.shader_module_format = SHADER_PACK_MODULE_FORMAT_SPIRV;
    caps.pipeline_cache_file = gpu_backend_pipeline_cache_file(k_gpu_backend_metal); // metal3-pipelines.bin
    caps.frames_in_flight = frames;
    caps.uniform_offset_alignment = k_metal_uniform_alignment; // constant buffer offsets: 256 is safe on all Apple GPUs
    caps.depth_stencil_format = k_gpu_format_d32_sfloat_s8_uint; // Apple GPUs have no Depth24Unorm_Stencil8
    caps.validation = getenv("MTL_DEBUG_LAYER") != nullptr ? 1u : 0u; // set before launch; not switchable here
    caps.checkpoints = 0;                   // no device-loss checkpoints
    caps.buffer_device_address = 1;         // MTLBuffer.gpuAddress: vertex fetch / memexport by 64-bit address
    caps.vertex_id_excludes_base_vertex = 0;// [[vertex_id]] includes vertexStart / baseVertex
    caps.point_sprites = 1;                 // [[point_size]] rasterizes sprites with [[point_coord]] (the frontend
                                            // skips point lists without it)
    caps.unit_point_size_only = 0;          // point_size up to 511
    caps.triangle_fans = 0;                 // no MTLPrimitiveTypeTriangleFan: the frontend expands fans to lists
    caps.clip_distance = 1;                 // [[clip_distance]]
    caps.geometry = 0;                      // no geometry stage (rect lists skipped by the frontend for now)
    caps.tessellation = 0;                  // Metal's compute-fed tessellation is not wired up yet
    caps.full_draw_index = 1;               // 32-bit indices are not clamped
    caps.sampler_mirror_clamp_to_edge = 1;  // MTLSamplerAddressModeMirrorClampToEdge (macOS)
    caps.pipeline_library = 0;              // no graphics pipeline libraries: whole pipelines only
    caps.pipeline_library_fast_link = 0;
    caps.max_stage_samplers = 1024;         // argument buffers tier 2 (Xenos needs 192)
    caps.max_stage_sampled_images = 65536;  // argument buffers tier 2 (Xenos needs 128)
    caps.max_stage_uniform_buffers = 31;    // buffer argument table entries
    caps.max_dynamic_uniform_buffers = 31;
    caps.max_bind_groups = 8;
    caps.pipeline_cache_loaded = 0;
    caps.pwl_float16 = 0;                   // RGBA16Unorm is filterable on Apple GPUs
    caps.vertex_snorm10_unpack = 0;         // MTLVertexFormatInt1010102Normalized exists
    caps.extended_dynamic_state = 0;        // pipelines keyed on full state (cull / depth / stencil set from it)
    metal_resources_fill_caps(b, caps);

    b.base.ops = &operations();
    b.base.frame_index_ptr = &b.frame_index;
    b.base.rendering_ptr = &b.rendering;
    b.base.rendering_width_ptr = &b.rendering_width;
    b.base.rendering_height_ptr = &b.rendering_height;
    if (!b.presentation_only)
        report_missing_ops(b, *b.base.ops);
    metal_log(b, "metal: %s, Metal 3, %u frames in flight%s%s", caps.device_name, frames,
              b.presentation_only ? " (presentation probe)" : "", b.stats_log ? ", timings every 120 frames" : "");
    *out = &m.release()->base;
    return k_gpu_ok;
}


// ---- the presentation probe (--metal-smoke) ----

namespace {

bool make_probe_pipeline(MetalBackend &m, NSString *path)
{
    NSError *error = nil;
    m.library = [m.device newLibraryWithURL:[NSURL fileURLWithPath:path] error:&error];
    if (!m.library) {
        metal_log_error(m, "loading the probe library", error);
        return false;
    }
    MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
    p.vertexFunction = [m.library newFunctionWithName:@"h3_rect"];
    p.fragmentFunction = [m.library newFunctionWithName:@"h3_rect_color"];
    if (!p.vertexFunction || !p.fragmentFunction)
        return false;
    p.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    p.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    NSFileManager *fs = NSFileManager.defaultManager;
    NSURL *cache = [[fs URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject
        URLByAppendingPathComponent:@"Halo3" isDirectory:YES];
    if ([fs createDirectoryAtURL:cache withIntermediateDirectories:YES attributes:nil error:nil]) {
        NSURL *archiveURL = [cache URLByAppendingPathComponent:@"metal3-pipelines.bin"];
        MTLBinaryArchiveDescriptor *desc = [MTLBinaryArchiveDescriptor new];
        if ([fs fileExistsAtPath:archiveURL.path])
            desc.url = archiveURL;
        m.probe_archive = [m.device newBinaryArchiveWithDescriptor:desc error:nil];
        if (!m.probe_archive && desc.url) {
            desc.url = nil;
            m.probe_archive = [m.device newBinaryArchiveWithDescriptor:desc error:nil];
        }
        if (m.probe_archive && [m.probe_archive addRenderPipelineFunctionsWithDescriptor:p error:nil]) {
            p.binaryArchives = @[m.probe_archive];
            NSURL *tmp = [cache URLByAppendingPathComponent:NSUUID.UUID.UUIDString];
            if ([m.probe_archive serializeToURL:tmp error:nil]) {
                if (rename(tmp.fileSystemRepresentation, archiveURL.fileSystemRepresentation))
                    [fs removeItemAtURL:tmp error:nil];
            }
        }
    }
    m.probe_pipeline = [m.device newRenderPipelineStateWithDescriptor:p error:&error];
    metal_log_error(m, "the probe pipeline", error);
    return m.probe_pipeline != nil;
}

// One frame of the probe: a triangle expanded to a rectangle, then one pixel of the synthesized corner read back into
// the slot's upload ring (read on the CPU once the slot's frame has finished).
bool probe_draw(MetalBackend &m, MetalUploadAllocation &readback)
{
    id<MTLTexture> color = m.drawable.texture;
    if (!m.probe_depth || m.probe_depth.width != color.width || m.probe_depth.height != color.height) {
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
            width:color.width height:color.height mipmapped:NO];
        d.storageMode = MTLStorageModeMemoryless;
        d.usage = MTLTextureUsageRenderTarget;
        m.probe_depth = [m.device newTextureWithDescriptor:d];
        if (!m.probe_depth)
            return false;
    }
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = color;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0.02, 0.05, 0.09, 1);
    pass.depthAttachment.texture = m.probe_depth;
    pass.depthAttachment.loadAction = MTLLoadActionClear;
    pass.depthAttachment.storeAction = MTLStoreActionDontCare;
    pass.depthAttachment.clearDepth = 1;
    static const float vertices[][8] = {
        {-.6f, -.5f, 0, 1, 0, 1, 0, 1}, {-.6f, .5f, 0, 1, 0, 1, 0, 1}, {.6f, -.5f, 0, 1, 0, 1, 0, 1}
    };
    MetalUploadAllocation v, args;
    if (!metal_upload_alloc(m, sizeof(vertices), 256, &v) || !metal_upload_alloc(m, sizeof(uint64_t), 256, &args) ||
        !metal_upload_alloc(m, 256, 256, &readback))
        return false;
    memcpy(v.cpu, vertices, sizeof(vertices));
    *(uint64_t *)args.cpu = v.gpu_address;
    metal_end_encoders(m);
    id<MTLRenderCommandEncoder> enc = [m.command_buffer renderCommandEncoderWithDescriptor:pass];
    if (!enc)
        return false;
    [enc setRenderPipelineState:m.probe_pipeline];
    [enc useResource:v.buffer usage:MTLResourceUsageRead stages:MTLRenderStageVertex];
    [enc setVertexBuffer:args.buffer offset:args.offset atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
    [enc endEncoding];
    id<MTLBlitCommandEncoder> blit = metal_blit_encoder(m);
    // In the synthesized corner, outside the triangle of the three inputs.
    [blit copyFromTexture:color sourceSlice:0 sourceLevel:0
             sourceOrigin:MTLOriginMake(color.width * 7 / 10, color.height * 3 / 10, 0)
               sourceSize:MTLSizeMake(1, 1, 1)
                 toBuffer:readback.buffer destinationOffset:readback.offset destinationBytesPerRow:256
  destinationBytesPerImage:256];
    metal_end_encoders(m);
    return true;
}

} // namespace

extern "C" int port_metal_smoke(const char *library, const char *pack_path)
{
    s_gpu_backend_create_info info = {};
    info.presentation_only = 1;
    info.frames_in_flight = k_metal_frames_max;
    s_gpu_backend *gpu;
    if (gpu_backend_create(k_gpu_backend_metal, &info, &gpu) != k_gpu_ok)
        return 1;
    std::unique_ptr<s_gpu_backend, decltype(&gpu_backend_destroy)> owner(gpu, gpu_backend_destroy);
    MetalBackend &m = metal(gpu);
    if (!make_probe_pipeline(m, [NSString stringWithUTF8String:library]))
        return 1;
    if (pack_path) {
        s_shader_pack *pack = shader_pack_open(pack_path);
        bool loaded = pack && gpu_pack_xenos_module(gpu, pack, 0);
        shader_pack_close(pack);
        if (!loaded) {
            port_write_error("Metal: the library did not supply module zero of the selected Xenos pack.\n");
            return 1;
        }
    }
    if (!port_window_open("Halo 3 Metal", 640, 360) ||
        gpu_surface_create(gpu, port_window_system(), nullptr, port_window_native_window()) != k_gpu_ok)
        return 1;
    const uint32_t slots = m.frame_count;
    MetalUploadAllocation samples[GPU_FRAMES_MAX] = {};
    auto green = [](const MetalUploadAllocation &a) { return a.cpu != nullptr && ((const uint8_t *)a.cpu)[1] == 255; };
    for (unsigned i = 0; i < 120; ++i) {
        @autoreleasepool {
            unsigned image;
            if (!port_window_pump() || gpu_frame_begin(gpu) != k_gpu_ok)
                return 1;
            const uint32_t slot = gpu_frame_index(gpu); // its previous frame has finished; its ring keeps the sample
            if (i >= slots && !green(samples[slot]))
                return 1;
            if (gpu_swapchain_acquire(gpu, &image) != k_gpu_ok || !probe_draw(m, samples[slot]) ||
                gpu_swapchain_present(gpu) != k_gpu_ok || gpu_frame_end(gpu, 0) != k_gpu_ok)
                return 1;
        }
    }
    for (unsigned i = 0; i < slots; ++i)
        if (metal_wait_slot(m, i) != k_gpu_ok || !green(samples[i]))
            return 1;
    port_write_error("Metal: 120 presented frames passed rectangle expansion and color readback.\n");
    return 0;
}
