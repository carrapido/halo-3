// port/sdk/runtime (macOS host): opens the Vulkan loader, libvulkan.1.dylib. RTLD_LOCAL keeps the loader's symbols
// out of the global namespace, where the game's own names live. Interface: port/sdk/d3d/vulkan_host.h.
#include "../d3d/vulkan_host.h"

#include <dlfcn.h>

void *port_vk_load_library(void)
{
    return dlopen("libvulkan.1.dylib", RTLD_NOW | RTLD_LOCAL);
}

void *port_vk_get_proc_addr(void *library, const char *name)
{
    return library != 0 ? dlsym(library, name) : 0;
}

void port_vk_unload_library(void *library)
{
    if (library != 0)
        dlclose(library);
}
