// port/sdk/audio (macOS host): the environment, log, drain thread, wake-up, clock and WAV-file services audio_output.c
// needs (interface: audio_host.h). The device itself is Core Audio's HALOutput unit (audio_macos.c).
#define _GNU_SOURCE
#include "port_audio.h"
#include "audio_host.h"
#include "../runtime/port_runtime.h"

#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern char **environ;

int PORT_MS_ABI port_audio_getenv(const char *name, char *value, unsigned capacity)
{
    const char *v = getenv(name);
    if (v == 0 || capacity == 0)
        return 0;
    unsigned i = 0;
    for (; v[i] != 0 && i + 1 < capacity; i++)
        value[i] = v[i];
    value[i] = 0;
    return 1;
}

void PORT_MS_ABI port_audio_log(const char *text) { port_write_error(text); }

// ---- threads, time, files ----

static pthread_t g_drain_thread;
static void (*g_drain_main)(void);

void * PORT_MS_ABI port_audio_thread_boost(void)
{
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    return 0;
}

void PORT_MS_ABI port_audio_thread_unboost(void *token) { (void)token; }

static pthread_mutex_t g_wake_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_wake_cv;
static pthread_once_t g_wake_once = PTHREAD_ONCE_INIT;
static unsigned g_wake_seq;

static void wake_init_once(void)
{
    pthread_condattr_t attr;
    pthread_condattr_init(&attr);
    pthread_cond_init(&g_wake_cv, &attr);
    pthread_condattr_destroy(&attr);
}

void port_audio_host_wake_init(void)
{
    pthread_once(&g_wake_once, wake_init_once);
    pthread_mutex_lock(&g_wake_mu);
    __atomic_store_n(&g_wake_seq, 0u, __ATOMIC_RELEASE);
    pthread_mutex_unlock(&g_wake_mu);
}

void port_audio_host_wake_close(void) {}

unsigned port_audio_host_wake_seq(void) { return __atomic_load_n(&g_wake_seq, __ATOMIC_ACQUIRE); }

void port_audio_host_wake_signal(void)
{
    pthread_once(&g_wake_once, wake_init_once);
    pthread_mutex_lock(&g_wake_mu);
    __atomic_add_fetch(&g_wake_seq, 1u, __ATOMIC_SEQ_CST);
    pthread_cond_broadcast(&g_wake_cv);
    pthread_mutex_unlock(&g_wake_mu);
}

void port_audio_host_wake_wait(unsigned seq, unsigned timeout_ms)
{
    pthread_once(&g_wake_once, wake_init_once);
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    ts.tv_sec += (time_t)(timeout_ms / 1000u);
    ts.tv_nsec += (long)(timeout_ms % 1000u) * 1000000L;
    if (ts.tv_nsec >= 1000000000L) {
        ts.tv_sec += 1;
        ts.tv_nsec -= 1000000000L;
    }
    pthread_mutex_lock(&g_wake_mu);
    while (__atomic_load_n(&g_wake_seq, __ATOMIC_ACQUIRE) == seq) {
        if (pthread_cond_timedwait(&g_wake_cv, &g_wake_mu, &ts) == ETIMEDOUT)
            break;
    }
    pthread_mutex_unlock(&g_wake_mu);
}

static void *drain_entry(void *parameter)
{
    (void)parameter;
    // writes to a pipe whose reader died fail with EPIPE instead of a process-wide SIGPIPE
    sigset_t pipe_signal;
    sigemptyset(&pipe_signal);
    sigaddset(&pipe_signal, SIGPIPE);
    pthread_sigmask(SIG_BLOCK, &pipe_signal, 0);
    g_drain_main();
    return 0;
}

void port_audio_host_thread_start(void (*main)(void))
{
    g_drain_main = main;
    pthread_create(&g_drain_thread, 0, drain_entry, 0);
}

void port_audio_host_thread_join(void) { pthread_join(g_drain_thread, 0); }

void port_audio_host_sleep_us(unsigned microseconds)
{
    struct timespec t = {(time_t)(microseconds / 1000000u), (long)(microseconds % 1000000u) * 1000L};
    while (nanosleep(&t, &t) != 0 && errno == EINTR)
        ;
}

unsigned long long port_audio_host_time_us(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (unsigned long long)t.tv_sec * 1000000ull + (unsigned long long)t.tv_nsec / 1000ull;
}

void *port_audio_host_file_create(const char *path) { return fopen(path, "wb"); }

int port_audio_host_file_write(void *file, const void *data, unsigned bytes)
{
    return fwrite(data, 1, bytes, (FILE *)file) == bytes;
}

void port_audio_host_file_update_header(void *file, const void *header, unsigned bytes)
{
    fseek((FILE *)file, 0, SEEK_SET);
    fwrite(header, 1, bytes, (FILE *)file);
    fseek((FILE *)file, 0, SEEK_END);
    fflush((FILE *)file);
}

void port_audio_host_file_close(void *file) { fclose((FILE *)file); }

