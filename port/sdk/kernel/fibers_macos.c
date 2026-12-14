// port/sdk/kernel (macOS host): the Win32 fiber API (GetCurrentFiber, ConvertThreadToFiber,
// ConvertFiberToThread, CreateFiber, DeleteFiber, SwitchToFiber) used by tag_resource_cache_paging and saved_film.
#define _GNU_SOURCE
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

typedef struct port_fiber {
    void *parameter;
    unsigned long sp;
    unsigned long regs[12]; // x19 through x30
    unsigned long simd[8]; // d8 through d15
    unsigned long fpcr, fpsr;
    unsigned short is_thread;
    void *stack_map;
    unsigned long stack_map_size;
    void (PORT_MS_ABI *start_routine)(void *);
} port_fiber;

_Static_assert(__builtin_offsetof(port_fiber, regs) == 16 &&
               __builtin_offsetof(port_fiber, simd) == 112 &&
               __builtin_offsetof(port_fiber, fpcr) == 176, "ARM64 fiber context offsets");

static __thread port_fiber *port_current_fiber;

__attribute__((naked)) static void port_fiber_swap(port_fiber *from, port_fiber *to)
{
    __asm__ volatile(
        "mov x2, sp\n\t"
        "str x2, [x0, #8]\n\t"
        "stp x19, x20, [x0, #16]\n\t"
        "stp x21, x22, [x0, #32]\n\t"
        "stp x23, x24, [x0, #48]\n\t"
        "stp x25, x26, [x0, #64]\n\t"
        "stp x27, x28, [x0, #80]\n\t"
        "stp x29, x30, [x0, #96]\n\t"
        "stp d8, d9, [x0, #112]\n\t"
        "stp d10, d11, [x0, #128]\n\t"
        "stp d12, d13, [x0, #144]\n\t"
        "stp d14, d15, [x0, #160]\n\t"
        "mrs x2, fpcr\n\t"
        "mrs x3, fpsr\n\t"
        "stp x2, x3, [x0, #176]\n\t"
        "ldp x2, x3, [x1, #176]\n\t"
        "msr fpcr, x2\n\t"
        "msr fpsr, x3\n\t"
        "ldp d8, d9, [x1, #112]\n\t"
        "ldp d10, d11, [x1, #128]\n\t"
        "ldp d12, d13, [x1, #144]\n\t"
        "ldp d14, d15, [x1, #160]\n\t"
        "ldp x19, x20, [x1, #16]\n\t"
        "ldp x21, x22, [x1, #32]\n\t"
        "ldp x23, x24, [x1, #48]\n\t"
        "ldp x25, x26, [x1, #64]\n\t"
        "ldp x27, x28, [x1, #80]\n\t"
        "ldp x29, x30, [x1, #96]\n\t"
        "ldr x2, [x1, #8]\n\t"
        "mov sp, x2\n\t"
        "ret\n\t"
    );
}

__attribute__((used)) static void port_fiber_entry_trampoline(void)
{
    port_fiber *self = port_current_fiber;
    if (self && self->start_routine)
        self->start_routine(self->parameter);
    pthread_exit(0);
}

void *PORT_MS_ABI GetCurrentFiber(void)
{
    return (void *)port_current_fiber;
}

void *PORT_MS_ABI ConvertThreadToFiber(void *parameter)
{
    if (port_current_fiber != 0)
        return (void *)port_current_fiber;
    port_fiber *f = (port_fiber *)calloc(1, sizeof(port_fiber));
    if (!f)
        return 0;
    f->parameter = parameter;
    f->is_thread = 1;
    port_current_fiber = f;
    return (void *)f;
}

int PORT_MS_ABI ConvertFiberToThread(void)
{
    port_fiber *f = port_current_fiber;
    if (!f || !f->is_thread)
        return 0;
    port_current_fiber = 0;
    free(f);
    return 1;
}

void *PORT_MS_ABI CreateFiber(unsigned long stack_size, void (PORT_MS_ABI *start_address)(void *), void *parameter)
{
    if (!start_address)
        return 0;
    unsigned long page = (unsigned long)getpagesize();
    unsigned long usable = stack_size < 65536ul ? 65536ul : ((stack_size + page - 1ul) & ~(page - 1ul));
    unsigned long total = usable + page; // 1 guard page at bottom

    void *mem = mmap(0, total, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (mem == MAP_FAILED)
        return 0;
    mprotect(mem, page, PROT_NONE);

    port_fiber *f = (port_fiber *)calloc(1, sizeof(port_fiber));
    if (!f) {
        munmap(mem, total);
        return 0;
    }

    f->parameter = parameter;
    f->is_thread = 0;
    f->stack_map = mem;
    f->stack_map_size = total;
    f->start_routine = start_address;
    f->sp = (unsigned long)((char *)mem + total) & ~15ul;
    f->regs[11] = (unsigned long)port_fiber_entry_trampoline;
    __asm__("mrs %0, fpcr" : "=r"(f->fpcr));

    return (void *)f;
}

void PORT_MS_ABI DeleteFiber(void *fiber)
{
    port_fiber *f = (port_fiber *)fiber;
    if (!f)
        return;
    if (f == port_current_fiber) {
        port_current_fiber = 0;
        pthread_exit(0);
    }
    if (!f->is_thread && f->stack_map)
        munmap(f->stack_map, f->stack_map_size);
    free(f);
}

void PORT_MS_ABI SwitchToFiber(void *fiber)
{
    port_fiber *to = (port_fiber *)fiber;
    port_fiber *from = port_current_fiber;
    if (!to || !from || to == from)
        return;
    port_current_fiber = to;
    port_fiber_swap(from, to);
}
