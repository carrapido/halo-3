// port/sdk/xhv (macOS host): the voice runtime's host services (xhv_host.h): the microphone, a thread, the clock.
//
// The microphone is a Core Audio HALOutput (AUHAL) unit with input enabled on element 1 and output disabled. The unit
// delivers mono float at the device's own rate; the real-time input callback low-passes and resamples it to 16 kHz
// mono 16-bit and pushes it into a single-producer/single-consumer lock-free ring. The capture thread
// (xhv_host_capture_read) pops 20 ms frames from the ring, waiting at most 100 ms before yielding to check stop.
//
// Device IDs are Core Audio device UIDs ("default" = the system default input). A default-input change, a device
// list change, a sample-rate change, the device dying or a stalled device restart the unit on the capture thread;
// a selected device that disappears falls back to the default and comes back when it is plugged in again.
//
// Microphone privacy (TCC): the first capture shows the system prompt (Info.plist NSMicrophoneUsageDescription).
// AVCaptureDevice's authorization status (AVFoundation loaded at run time) reports a denial: open refuses, and a
// capture whose prompt is answered "Don't Allow" stops (read returns -1) instead of streaming silence.
#include "xhv_host.h"
#include "../runtime/port_config.h"
#include "../runtime/port_runtime.h"

#include <AudioUnit/AudioUnit.h>
#include <CoreAudio/CoreAudio.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <errno.h>
#include <math.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

const char *xhv_host_getenv(const char *name) { return getenv(name); }

void xhv_host_log(const char *text) { port_write_error(text); }

unsigned xhv_host_mic_device(char *out, unsigned capacity)
{
    return (unsigned)port_config_mic_device(out, (unsigned long)capacity);
}

unsigned xhv_host_time_ms(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (unsigned)((unsigned long long)t.tv_sec * 1000ull + (unsigned long long)t.tv_nsec / 1000000ull);
}

void xhv_host_sleep_ms(unsigned milliseconds)
{
    struct timespec t = {(time_t)(milliseconds / 1000u), (long)(milliseconds % 1000u) * 1000000L};
    while (nanosleep(&t, &t) != 0 && errno == EINTR)
        ;
}

// ---- the thread ----

static pthread_t g_thread;
static void (*g_thread_main)(void);

static void *thread_entry(void *parameter)
{
    (void)parameter;
    g_thread_main();
    return 0;
}

int xhv_host_thread_start(void (*main)(void))
{
    g_thread_main = main;
    return pthread_create(&g_thread, 0, thread_entry, 0) == 0;
}

void xhv_host_thread_join(void) { pthread_join(g_thread, 0); }

// ---- small helpers ----

static int is_default_device(const char *device_id)
{
    return device_id == 0 || device_id[0] == 0 || strcmp(device_id, "default") == 0;
}

static void log_line(const char *format, ...) __attribute__((format(printf, 1, 2)));
static void log_line(const char *format, ...)
{
    char text[512];
    va_list args;
    va_start(args, format);
    vsnprintf(text, sizeof(text), format, args);
    va_end(args);
    xhv_host_log(text);
}

// UTF-8 copy of a CFString, truncated on a character boundary.
static void cfstring_copy(CFStringRef s, char *out, unsigned capacity)
{
    if (capacity == 0)
        return;
    out[0] = 0;
    if (s == 0)
        return;
    if (CFStringGetCString(s, out, (CFIndex)capacity, kCFStringEncodingUTF8))
        return;
    char big[1024];
    if (!CFStringGetCString(s, big, (CFIndex)sizeof(big), kCFStringEncodingUTF8))
        return;
    unsigned n = 0;
    while (big[n] != 0 && n + 1 < capacity)
        n++;
    while (n > 0 && ((unsigned char)big[n] & 0xC0u) == 0x80u)
        n--;
    memcpy(out, big, n);
    out[n] = 0;
}

// ---- Core Audio devices ----

static AudioObjectPropertyAddress prop(AudioObjectPropertySelector selector, AudioObjectPropertyScope scope)
{
    AudioObjectPropertyAddress a = {selector, scope, kAudioObjectPropertyElementMain};
    return a;
}

static AudioObjectID default_input_device(void)
{
    AudioObjectPropertyAddress a = prop(kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal);
    AudioObjectID device = kAudioObjectUnknown;
    UInt32 size = sizeof(device);
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, 0, &size, &device) != noErr)
        return kAudioObjectUnknown;
    return device;
}

static unsigned input_channels(AudioObjectID device)
{
    AudioObjectPropertyAddress a = prop(kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeInput);
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(device, &a, 0, 0, &size) != noErr || size < sizeof(AudioBufferList))
        return 0;
    AudioBufferList *list = (AudioBufferList *)malloc(size);
    if (list == 0)
        return 0;
    unsigned channels = 0;
    if (AudioObjectGetPropertyData(device, &a, 0, 0, &size, list) == noErr) {
        for (UInt32 i = 0; i < list->mNumberBuffers; i++)
            channels += list->mBuffers[i].mNumberChannels;
    }
    free(list);
    return channels;
}

static int device_alive(AudioObjectID device)
{
    AudioObjectPropertyAddress a = prop(kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal);
    UInt32 alive = 0, size = sizeof(alive);
    if (AudioObjectGetPropertyData(device, &a, 0, 0, &size, &alive) != noErr)
        return 0;
    return alive != 0;
}

static void device_string(AudioObjectID device, AudioObjectPropertySelector selector, char *out, unsigned capacity)
{
    if (capacity != 0)
        out[0] = 0;
    AudioObjectPropertyAddress a = prop(selector, kAudioObjectPropertyScopeGlobal);
    CFStringRef s = 0;
    UInt32 size = sizeof(s);
    if (AudioObjectGetPropertyData(device, &a, 0, 0, &size, &s) == noErr && s != 0) {
        cfstring_copy(s, out, capacity);
        CFRelease(s);
    }
}

// All devices (malloc'd), or 0.
static AudioObjectID *all_devices(unsigned *count)
{
    *count = 0;
    AudioObjectPropertyAddress a = prop(kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal);
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &a, 0, 0, &size) != noErr || size == 0)
        return 0;
    AudioObjectID *ids = (AudioObjectID *)malloc(size);
    if (ids == 0)
        return 0;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, 0, &size, ids) != noErr) {
        free(ids);
        return 0;
    }
    *count = size / (UInt32)sizeof(AudioObjectID);
    return ids;
}

static AudioObjectID find_input_device(const char *uid)
{
    unsigned count = 0;
    AudioObjectID *ids = all_devices(&count);
    AudioObjectID found = kAudioObjectUnknown;
    for (unsigned i = 0; i < count && found == kAudioObjectUnknown; i++) {
        char id[XHV_DEVICE_ID_MAX];
        device_string(ids[i], kAudioDevicePropertyDeviceUID, id, sizeof(id));
        if (id[0] != 0 && strcmp(id, uid) == 0 && input_channels(ids[i]) > 0)
            found = ids[i];
    }
    free(ids);
    return found;
}

unsigned xhv_host_capture_devices(xhv_capture_device *out, unsigned capacity)
{
    if (out == 0 || capacity == 0)
        return 0;
    if (capacity > XHV_MAX_DEVICES)
        capacity = XHV_MAX_DEVICES;
    unsigned total = 0, count = 0;
    AudioObjectID *ids = all_devices(&total);
    for (unsigned i = 0; i < total && count < capacity; i++) {
        if (input_channels(ids[i]) == 0)
            continue;
        xhv_capture_device *dev = &out[count];
        device_string(ids[i], kAudioDevicePropertyDeviceUID, dev->id, sizeof(dev->id));
        if (dev->id[0] == 0 || strcmp(dev->id, "default") == 0 || strcmp(dev->id, "off") == 0)
            continue;
        device_string(ids[i], kAudioObjectPropertyName, dev->name, sizeof(dev->name));
        if (dev->name[0] == 0)
            snprintf(dev->name, sizeof(dev->name), "%s", dev->id);
        int duplicate = 0;
        for (unsigned k = 0; k < count; k++)
            if (strcmp(out[k].id, dev->id) == 0)
                duplicate = 1;
        if (!duplicate)
            count++;
    }
    free(ids);
    return count;
}

// ---- microphone privacy (AVCaptureDevice authorizationStatusForMediaType:, through the Objective-C runtime) ----

enum { k_auth_unknown = -1, k_auth_not_determined = 0, k_auth_restricted = 1, k_auth_denied = 2, k_auth_authorized = 3 };

static struct {
    int tried;
    void *cls;
    void *sel;
    void *media;
    long (*send)(void *, void *, void *);
} g_av;

static int mic_authorization(void)
{
    if (!g_av.tried) {
        g_av.tried = 1;
        void *av = dlopen("/System/Library/Frameworks/AVFoundation.framework/AVFoundation", RTLD_LAZY | RTLD_LOCAL);
        void *(*get_class)(const char *) = (void *(*)(const char *))dlsym(RTLD_DEFAULT, "objc_getClass");
        void *(*register_sel)(const char *) = (void *(*)(const char *))dlsym(RTLD_DEFAULT, "sel_registerName");
        void *send = dlsym(RTLD_DEFAULT, "objc_msgSend");
        void **media = av ? (void **)dlsym(av, "AVMediaTypeAudio") : 0;
        if (get_class && register_sel && send && media && *media) {
            g_av.cls = get_class("AVCaptureDevice");
            g_av.sel = register_sel("authorizationStatusForMediaType:");
            g_av.media = *media;
            g_av.send = (long (*)(void *, void *, void *))send;
        }
    }
    if (g_av.cls == 0 || g_av.send == 0)
        return k_auth_unknown;
    long status = g_av.send(g_av.cls, g_av.sel, g_av.media);
    return status >= k_auth_not_determined && status <= k_auth_authorized ? (int)status : k_auth_unknown;
}

static void log_denied(void)
{
    xhv_host_log("xhv: microphone access denied (System Settings > Privacy & Security > Microphone); "
                 "voice capture off\n");
}

// ---- capture: the AUHAL unit, the resampler, the ring ----

#define RING_SAMPLES 16384u                  // ~1 s at 16 kHz, a power of two
#define RING_MASK (RING_SAMPLES - 1u)
#define RENDER_FRAMES 16384u                 // the largest device slice taken in one callback
#define MAX_LATENCY_SAMPLES 5120u            // 320 ms: a lagging reader skips stale audio
#define KEEP_SAMPLES 640u                    // what remains after a skip: two frames
#define OUT_RATE 16000.0
#define STALL_MS 2000u                       // a running unit without callbacks this long is restarted
#define RETRY_MS 1000u                       // without a device, look for one this often

typedef struct {
    float b0, b1, b2, a1, a2, z1, z2;
} biquad;

static struct {
    // owned by the game thread (open/close) and the capture thread (read); never both at once
    int opened;
    AudioUnit unit;
    AudioObjectID device;
    int system_listeners;
    int explicit_device;
    char requested[XHV_DEVICE_ID_MAX];
    int permission_pending;
    unsigned permission_checked_ms;
    unsigned last_callbacks;
    unsigned last_progress_ms;
    unsigned last_retry_ms;
    // owned by the input callback while the unit runs (set up while it is stopped)
    float render[RENDER_FRAMES];
    double step, pos;
    float last;
    int filter;
    biquad lp[2];
    // shared
    short ring[RING_SAMPLES];
    _Atomic uint32_t write, read;
    _Atomic uint32_t callbacks;
    _Atomic uint32_t dropped;
    _Atomic int reconfigure;
    dispatch_semaphore_t ready;
} g_cap;

static void biquad_lowpass(biquad *f, double rate, double cutoff, double q)
{
    double w0 = 2.0 * M_PI * cutoff / rate, c = cos(w0), alpha = sin(w0) / (2.0 * q), a0 = 1.0 + alpha;
    f->b0 = (float)((1.0 - c) * 0.5 / a0);
    f->b1 = (float)((1.0 - c) / a0);
    f->b2 = f->b0;
    f->a1 = (float)(-2.0 * c / a0);
    f->a2 = (float)((1.0 - alpha) / a0);
    f->z1 = f->z2 = 0.0f;
}

static inline float biquad_run(biquad *f, float x)
{
    float y = f->b0 * x + f->z1;
    f->z1 = f->b1 * x - f->a1 * y + f->z2;
    f->z2 = f->b2 * x - f->a2 * y;
    return y;
}

static void resampler_reset(double device_rate)
{
    g_cap.step = device_rate / OUT_RATE;
    g_cap.pos = 0.0;
    g_cap.last = 0.0f;
    g_cap.filter = device_rate > OUT_RATE + 1.0;
    if (g_cap.filter) {
        // 4th-order Butterworth at 7 kHz, under the 8 kHz Nyquist limit of the output
        biquad_lowpass(&g_cap.lp[0], device_rate, 7000.0, 0.54119610);
        biquad_lowpass(&g_cap.lp[1], device_rate, 7000.0, 1.30656296);
    }
}

static inline short to_pcm16(float v)
{
    v *= 32767.0f;
    if (v > 32767.0f)
        v = 32767.0f;
    if (v < -32768.0f)
        v = -32768.0f;
    return (short)lrintf(v);
}

// Real-time thread: no locks, no allocation, no logging.
static void resample_push(const float *in, UInt32 frames)
{
    uint32_t w = atomic_load_explicit(&g_cap.write, memory_order_relaxed);
    uint32_t r = atomic_load_explicit(&g_cap.read, memory_order_acquire);
    uint32_t dropped = 0;
    double step = g_cap.step, pos = g_cap.pos;
    float last = g_cap.last;
    for (UInt32 i = 0; i < frames; i++) {
        float x = in[i];
        if (x != x)
            x = 0.0f;
        if (g_cap.filter)
            x = biquad_run(&g_cap.lp[1], biquad_run(&g_cap.lp[0], x));
        while (pos < 1.0) {
            float y = last + (x - last) * (float)pos;
            if (w - r < RING_SAMPLES)
                g_cap.ring[w++ & RING_MASK] = to_pcm16(y);
            else
                dropped++;
            pos += step;
        }
        pos -= 1.0;
        last = x;
    }
    g_cap.pos = pos;
    g_cap.last = last;
    atomic_store_explicit(&g_cap.write, w, memory_order_release);
    if (dropped != 0)
        atomic_fetch_add_explicit(&g_cap.dropped, dropped, memory_order_relaxed);
}

static OSStatus input_proc(void *ref, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time, UInt32 bus,
    UInt32 frames, AudioBufferList *unused)
{
    (void)ref;
    (void)unused;
    atomic_fetch_add_explicit(&g_cap.callbacks, 1u, memory_order_relaxed);
    if (frames > RENDER_FRAMES) {
        atomic_fetch_add_explicit(&g_cap.dropped, frames, memory_order_relaxed);
        return noErr;
    }
    AudioBufferList list;
    list.mNumberBuffers = 1;
    list.mBuffers[0].mNumberChannels = 1;
    list.mBuffers[0].mDataByteSize = frames * (UInt32)sizeof(float);
    list.mBuffers[0].mData = g_cap.render;
    OSStatus status = AudioUnitRender(g_cap.unit, flags, time, bus, frames, &list);
    if (status != noErr)
        return status; // transient (format change in flight); a dead device is caught by its listeners
    resample_push(g_cap.render, frames);
    dispatch_semaphore_signal(g_cap.ready);
    return noErr;
}

// HAL notification thread: only flags the capture thread.
static OSStatus on_property(AudioObjectID object, UInt32 count, const AudioObjectPropertyAddress *addresses,
    void *client)
{
    (void)object;
    (void)count;
    (void)addresses;
    (void)client;
    atomic_store(&g_cap.reconfigure, 1);
    dispatch_semaphore_signal(g_cap.ready);
    return noErr;
}

static const AudioObjectPropertySelector k_system_props[] = {
    kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDevices};
static const AudioObjectPropertySelector k_device_props[] = {
    kAudioDevicePropertyDeviceIsAlive, kAudioDevicePropertyNominalSampleRate};

static void watch(AudioObjectID object, const AudioObjectPropertySelector *selectors, unsigned count, int add)
{
    for (unsigned i = 0; i < count; i++) {
        AudioObjectPropertyAddress a = prop(selectors[i], kAudioObjectPropertyScopeGlobal);
        if (add)
            AudioObjectAddPropertyListener(object, &a, on_property, 0);
        else
            AudioObjectRemovePropertyListener(object, &a, on_property, 0);
    }
}

static void stop_unit(void)
{
    if (g_cap.unit != 0) {
        AudioOutputUnitStop(g_cap.unit); // synchronous: no callback runs after it returns
        AudioUnitUninitialize(g_cap.unit);
        AudioComponentInstanceDispose(g_cap.unit);
        g_cap.unit = 0;
    }
    if (g_cap.device != kAudioObjectUnknown) {
        watch(g_cap.device, k_device_props, 2, 0);
        g_cap.device = kAudioObjectUnknown;
    }
}

// Starts capture from `device`; 0 (logged) on failure.
static int start_unit(AudioObjectID device)
{
    AudioComponentDescription desc = {kAudioUnitType_Output, kAudioUnitSubType_HALOutput, kAudioUnitManufacturer_Apple,
        0, 0};
    AudioComponent component = AudioComponentFindNext(0, &desc);
    AudioUnit unit = 0;
    OSStatus status = component ? AudioComponentInstanceNew(component, &unit) : kAudioUnitErr_NoConnection;
    const char *step = "create";
    if (status == noErr) {
        UInt32 on = 1, off = 0;
        step = "enable input";
        status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &on,
            sizeof(on));
        if (status == noErr)
            status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &off,
                sizeof(off));
    }
    if (status == noErr) {
        step = "select device";
        status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device,
            sizeof(device));
    }
    double rate = 0.0;
    if (status == noErr) {
        step = "read device format";
        AudioStreamBasicDescription hw;
        UInt32 size = sizeof(hw);
        memset(&hw, 0, sizeof(hw));
        status = AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &hw, &size);
        rate = hw.mSampleRate;
        if (status == noErr && !(rate >= 4000.0 && rate <= 768000.0))
            status = kAudioUnitErr_FormatNotSupported;
    }
    if (status == noErr) {
        step = "set capture format";
        AudioStreamBasicDescription fmt;
        memset(&fmt, 0, sizeof(fmt));
        fmt.mSampleRate = rate; // the AUHAL converts format and channels, not rate: the callback resamples
        fmt.mFormatID = kAudioFormatLinearPCM;
        fmt.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved;
        fmt.mBytesPerPacket = 4;
        fmt.mFramesPerPacket = 1;
        fmt.mBytesPerFrame = 4;
        fmt.mChannelsPerFrame = 1;
        fmt.mBitsPerChannel = 32;
        status = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &fmt,
            sizeof(fmt));
    }
    if (status == noErr) {
        step = "set callback";
        AURenderCallbackStruct callback = {input_proc, 0};
        status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
            &callback, sizeof(callback));
    }
    if (status == noErr) {
        step = "initialize";
        resampler_reset(rate);
        g_cap.unit = unit; // the callback reads it; set before the unit can run
        status = AudioUnitInitialize(unit);
    }
    if (status == noErr) {
        step = "start";
        status = AudioOutputUnitStart(unit);
        if (status != noErr)
            AudioUnitUninitialize(unit);
    }
    if (status != noErr) {
        if (unit != 0)
            AudioComponentInstanceDispose(unit);
        g_cap.unit = 0;
        log_line("xhv: the microphone did not start (Core Audio %s failed, error %d)\n", step, (int)status);
        return 0;
    }
    g_cap.device = device;
    watch(device, k_device_props, 2, 1);
    g_cap.last_callbacks = atomic_load(&g_cap.callbacks);
    g_cap.last_progress_ms = xhv_host_time_ms();
    return 1;
}

// The device capture should use now: the selected one while it is present, else the default (or unknown).
static AudioObjectID wanted_device(void)
{
    if (g_cap.explicit_device) {
        AudioObjectID device = find_input_device(g_cap.requested);
        if (device != kAudioObjectUnknown)
            return device;
    }
    AudioObjectID device = default_input_device();
    if (device != kAudioObjectUnknown && input_channels(device) == 0)
        device = kAudioObjectUnknown;
    return device;
}

static void log_device(const char *what, AudioObjectID device)
{
    char name[XHV_DEVICE_NAME_MAX];
    device_string(device, kAudioObjectPropertyName, name, sizeof(name));
    log_line("xhv: %s [%s]\n", what, name[0] ? name : "unnamed");
}

// Capture thread: follow device changes. Returns 1 while a unit runs, 0 while there is no device.
static int reconfigure_device(int force)
{
    AudioObjectID want = wanted_device();
    if (!force && want == g_cap.device && g_cap.unit != 0 && device_alive(want))
        return 1;
    int had_unit = g_cap.unit != 0;
    stop_unit();
    if (want == kAudioObjectUnknown) {
        if (had_unit)
            xhv_host_log("xhv: the microphone was disconnected; waiting for an input device\n");
        return 0;
    }
    if (!start_unit(want))
        return 0;
    log_device("microphone is now", want);
    return 1;
}

static void reset_ring(void)
{
    atomic_store(&g_cap.write, 0u);
    atomic_store(&g_cap.read, 0u);
    atomic_store(&g_cap.dropped, 0u);
}

int xhv_host_capture_open(const char *device_id, const char **backend)
{
    if (g_cap.opened)
        xhv_host_capture_close();

    int auth = mic_authorization();
    if (auth == k_auth_denied || auth == k_auth_restricted) {
        log_denied();
        return 0;
    }
    g_cap.permission_pending = auth == k_auth_not_determined;
    g_cap.permission_checked_ms = xhv_host_time_ms();

    if (g_cap.ready == 0)
        g_cap.ready = dispatch_semaphore_create(0);
    g_cap.explicit_device = !is_default_device(device_id);
    snprintf(g_cap.requested, sizeof(g_cap.requested), "%s", g_cap.explicit_device ? device_id : "default");

    AudioObjectID device = kAudioObjectUnknown;
    if (g_cap.explicit_device) {
        device = find_input_device(g_cap.requested);
        if (device == kAudioObjectUnknown)
            xhv_host_log("xhv: selected microphone unavailable; falling back to default\n");
    }
    if (device == kAudioObjectUnknown)
        device = wanted_device();
    if (device == kAudioObjectUnknown) {
        xhv_host_log("xhv: no microphone (Core Audio has no input device)\n");
        return 0;
    }

    reset_ring();
    atomic_store(&g_cap.reconfigure, 0);
    watch(kAudioObjectSystemObject, k_system_props, 2, 1);
    g_cap.system_listeners = 1;
    if (!start_unit(device)) {
        watch(kAudioObjectSystemObject, k_system_props, 2, 0);
        g_cap.system_listeners = 0;
        return 0;
    }
    if (g_cap.permission_pending)
        xhv_host_log("xhv: asking for microphone access (System Settings > Privacy & Security > Microphone)\n");
    g_cap.last_retry_ms = xhv_host_time_ms();
    g_cap.opened = 1;
    *backend = "coreaudio";
    return 1;
}

int xhv_host_capture_read(short *pcm, unsigned samples)
{
    if (!g_cap.opened || pcm == 0)
        return -1;
    if (samples == 0)
        return 1;
    if (samples > RING_SAMPLES / 2u)
        return -1;
    unsigned start = xhv_host_time_ms();
    unsigned done = 0;
    for (;;) {
        unsigned now = xhv_host_time_ms();

        if (g_cap.permission_pending && (unsigned)(now - g_cap.permission_checked_ms) >= 500u) {
            g_cap.permission_checked_ms = now;
            int auth = mic_authorization();
            if (auth == k_auth_denied || auth == k_auth_restricted) {
                log_denied();
                return -1;
            }
            if (auth != k_auth_not_determined)
                g_cap.permission_pending = 0;
        }

        if (atomic_exchange(&g_cap.reconfigure, 0)) {
            reconfigure_device(0);
            g_cap.last_retry_ms = now;
        }
        if (g_cap.unit == 0) {
            if ((unsigned)(now - g_cap.last_retry_ms) >= RETRY_MS) {
                g_cap.last_retry_ms = now;
                reconfigure_device(0);
            }
        } else if (!g_cap.permission_pending) {
            unsigned callbacks = atomic_load_explicit(&g_cap.callbacks, memory_order_relaxed);
            if (callbacks != g_cap.last_callbacks) {
                g_cap.last_callbacks = callbacks;
                g_cap.last_progress_ms = now;
            } else if ((unsigned)(now - g_cap.last_progress_ms) >= STALL_MS) {
                xhv_host_log("xhv: the microphone stalled; restarting it\n");
                reconfigure_device(1);
                g_cap.last_retry_ms = now;
                g_cap.last_progress_ms = now;
            }
        }

        uint32_t r = atomic_load_explicit(&g_cap.read, memory_order_relaxed);
        uint32_t w = atomic_load_explicit(&g_cap.write, memory_order_acquire);
        uint32_t avail = w - r;
        if (done == 0 && avail > MAX_LATENCY_SAMPLES) {
            r = w - KEEP_SAMPLES; // fell behind (a suspended process): no burst of stale frames
            avail = KEEP_SAMPLES;
        }
        unsigned take = avail < samples - done ? (unsigned)avail : samples - done;
        for (unsigned i = 0; i < take; i++)
            pcm[done + i] = g_cap.ring[(r + i) & RING_MASK];
        atomic_store_explicit(&g_cap.read, r + take, memory_order_release);
        done += take;
        if (done == samples)
            return 1;

        unsigned elapsed = (unsigned)(xhv_host_time_ms() - start);
        if (elapsed >= 100u) {
            if (done == 0)
                return 0;
            memset(pcm + done, 0, (size_t)(samples - done) * sizeof(short));
            return 1;
        }
        dispatch_semaphore_wait(g_cap.ready,
            dispatch_time(DISPATCH_TIME_NOW, (int64_t)(100u - elapsed) * (int64_t)NSEC_PER_MSEC));
    }
}

void xhv_host_capture_close(void)
{
    stop_unit();
    if (g_cap.system_listeners) {
        watch(kAudioObjectSystemObject, k_system_props, 2, 0);
        g_cap.system_listeners = 0;
    }
    atomic_store(&g_cap.reconfigure, 0);
    reset_ring();
    g_cap.permission_pending = 0;
    g_cap.opened = 0;
}
