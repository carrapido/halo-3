// port/sdk/kernel (macOS host): the loaded-module and address-space queries of the game's minidump writer and tag
// resource thread lock (cseries/xenon_minidump.cpp, cache/tag_resource_cache_thread_lock.cpp). Retail answers them
// from the Xbox kernel (0x826f2c18..0x826f33f0: the loader's module list, each module's PE section table, the page
// protections of the title's address ranges); here the process's loaded images that have a guest mapping (dyld), their
// segments, and the Mach VM regions (mach_vm_region).
#define _GNU_SOURCE
#include "../include/port_tag_address.h"
#include <mach-o/dyld.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

typedef unsigned int port_dword;

typedef struct port_minidump_module_info { // s_xenon_minidump_module_info, 280 bytes
    port_dword image_base, image_size, timestamp, checksum, flags; // flags bit 0: a shared library (a DLL)
    char filename[260];
} port_minidump_module_info;

typedef struct port_module_section { // the PE section record retail reads: address, size, name
    port_dword address, size;
    char name[8];
} port_module_section;

typedef struct port_memory_range {
    port_dword address, size, protection; // protection: 4 (PAGE_READWRITE) as retail reports
} port_memory_range;

typedef struct port_module_query {
    long wanted, index;
    port_minidump_module_info *info;
    long section;               // >= 0: the section wanted
    port_module_section *section_out;
    long section_count;
    int found;
} port_module_query;

// Only images with a guest mapping can appear in a retail 32-bit minidump.
static int port_module_query_run(port_module_query *query)
{
    for (uint32_t i = 0; i < _dyld_image_count(); ++i) {
        const struct mach_header_64 *header = (const struct mach_header_64 *)_dyld_get_image_header(i);
        if (!port_guest_lookup(header) || query->index++ != query->wanted) continue;
        const struct load_command *lc = (const struct load_command *)(header + 1);
        unsigned count = 0;
        for (unsigned n = 0; n < header->ncmds; ++n) {
            if (lc->cmd == LC_SEGMENT_64) {
                const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
                const struct section_64 *sec = (const struct section_64 *)(seg + 1);
                for (unsigned k = 0; k < seg->nsects; ++k) {
                    unsigned address = port_guest_lookup((void *)(sec[k].addr + _dyld_get_image_vmaddr_slide(i)));
                    if (!address) continue;
                    if (query->section == (long)count && query->section_out) {
                        query->section_out->address = address;
                        query->section_out->size = sec[k].size;
                        memcpy(query->section_out->name, sec[k].sectname, 8);
                    }
                    ++count;
                }
            }
            lc = (const struct load_command *)((const char *)lc + lc->cmdsize);
        }
        if (query->info) {
            memset(query->info, 0, sizeof(*query->info));
            query->info->image_base = port_guest_lookup(header);
            snprintf(query->info->filename, sizeof(query->info->filename), "%s", _dyld_get_image_name(i));
        }
        query->section_count = count;
        return query->section < 0 || (unsigned)query->section < count;
    }
    return 0;
}

long long PORT_MS_ABI xenon_minidump_get_loaded_module_count(void)
{
    long long count = 0;
    for (uint32_t i = 0; i < _dyld_image_count(); ++i)
        if (port_guest_lookup(_dyld_get_image_header(i))) ++count;
    return count;
}

int PORT_MS_ABI xenon_minidump_get_module_info(int module, port_minidump_module_info *info)
{
    memset(info, 0, sizeof(*info));
    port_module_query query = { module, 0, info, -1, 0, 0, 0 };
    return module >= 0 && port_module_query_run(&query);
}

int PORT_MS_ABI tag_resource_cache_module_section_count(int module)
{
    port_module_query query = { module, 0, 0, -1, 0, 0, 0 };
    return module >= 0 && port_module_query_run(&query) ? (int)query.section_count : 0;
}

int PORT_MS_ABI tag_resource_cache_module_get_section(int module, unsigned int section_index, port_module_section *section)
{
    port_module_query query = { module, 0, 0, (long)section_index, section, 0, 0 };
    return module >= 0 && port_module_query_run(&query) && (long)section_index < query.section_count;
}

// The next readable range at or above `address` (a handle: 0 starts the walk) in the 32-bit address space: fills
// *range and returns where the walk continues (the range's end), or 0 when no readable memory is left.
int PORT_MS_ABI tag_resource_cache_next_readable_memory_range(int address, port_memory_range *range)
{
    range->address = range->size = range->protection = 0;
    unsigned int cursor = (unsigned int)address, guest, length;
    uintptr_t host;
    while ((guest = port_guest_next_range(cursor, &host, &length)) != 0) {
        mach_vm_address_t pos = host, limit = host + length;
        while (pos < limit) {
            mach_vm_address_t start = pos;
            mach_vm_size_t size = 0;
            vm_region_basic_info_data_64_t info;
            mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
            mach_port_t object = MACH_PORT_NULL;
            kern_return_t kr = mach_vm_region(mach_task_self(), &start, &size, VM_REGION_BASIC_INFO_64,
                                              (vm_region_info_t)&info, &count, &object);
            if (object != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), object);
            if (kr != KERN_SUCCESS || start >= limit || start + size <= pos) break;
            mach_vm_address_t end = start + size < limit ? start + size : limit;
            if (start < pos) start = pos;
            if (info.protection & VM_PROT_READ) {
                range->address = guest + (unsigned int)(start - host);
                range->size = (unsigned int)(end - start);
                range->protection = 4;
                return (int)(range->address + range->size);
            }
            pos = end;
        }
        cursor = guest + length;
        if (cursor <= guest) break;
    }
    return 0;
}
